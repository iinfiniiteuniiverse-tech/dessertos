#!/usr/bin/env python3
"""Build berberis17.tar.gz from Google's public Android 17 emulator image.

Pure Python 3.8+ (stdlib only): works on macOS, Linux, and Windows with no
Docker and no root privileges. The output bundle matches the layout expected by
dessert_berberis_stage() in usb/hook.sh (docs/arm-translation.md).

  python3 tools/make_berberis17.py --download
  python3 tools/make_berberis17.py --input path/to/x86_64-37.0_r08.zip
  python3 tools/make_berberis17.py --input path/to/system.img --output berberis17.tar.gz
  python3 tools/make_berberis17.py --dry-run
"""
import argparse
import hashlib
import io
import os
import stat
import struct
import sys
import tarfile
import tempfile
import urllib.request
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import lp_extract  # noqa: E402

DEFAULT_URL = 'https://dl.google.com/android/repository/sys-img/google_apis/x86_64-37.0_r08.zip'
DEFAULT_OUTPUT = 'berberis17.tar.gz'

ELF_MAGIC = b'\x7fELF'
ELFCLASS64 = 2
ELF_X86_64 = 62
ELF_AARCH64 = 183

REQUIRED_SINGLE = [
    ('system/lib64/libndk_translation.so', 'lib64/libndk_translation.so', 0o644, ELF_X86_64),
    ('system/lib64/libberberis_exec_region.so', 'lib64/libberberis_exec_region.so', 0o644, ELF_X86_64),
    ('system/bin/arm64/app_process64', 'bin_arm64/app_process64', 0o755, ELF_AARCH64),
    ('system/bin/arm64/linker64', 'bin_arm64/linker64', 0o755, ELF_AARCH64),
    ('system/bin/ndk_translation_program_runner_binfmt_misc_arm64',
     'bin/ndk_translation_program_runner_binfmt_misc_arm64', 0o755, ELF_X86_64),
]

CPUINFO_CANDIDATES = (
    'system/etc/berberis/cpuinfo.arm64.txt',
    'system/etc/cpuinfo.arm64.txt',
)

ARM64_LIB_DIR_CANDIDATES = (
    'system/lib64/arm64',
    'system/lib64/berberis/arm64',
)

REQUIRED_ARM64_LIBS = ('libc.so', 'libnative_bridge_vdso.so')


class Ext4:
    """Minimal read-only ext2/ext3/ext4 reader (32/64-bit descriptors, extents, indirect blocks)."""

    def __init__(self, path):
        self.f = open(path, 'rb')
        try:
            self.f.seek(1024)
            sb = self.f.read(1024)
            if len(sb) < 0x100:
                raise ValueError(f'Not an ext4 image (too small): {path}')
            magic = struct.unpack_from('<H', sb, 0x38)[0]
            if magic != 0xEF53:
                raise ValueError(f'Not an ext2/3/4 filesystem (magic {magic:#x}): {path}')
            self.block_size = 1024 << struct.unpack_from('<I', sb, 0x18)[0]
            self.inodes_per_group = struct.unpack_from('<I', sb, 0x28)[0]
            self.inode_size = struct.unpack_from('<H', sb, 0x58)[0]
            if self.inode_size < 128:
                self.inode_size = 128
            feature_incompat = struct.unpack_from('<I', sb, 0x60)[0]
            self.is_64bit = bool(feature_incompat & 0x80)
            desc_size = struct.unpack_from('<H', sb, 0xFE)[0] if self.is_64bit else 32
            self.desc_size = max(32, desc_size)
            self.bgdt_offset = self.block_size if self.block_size > 1024 else 2048
        except Exception:
            self.f.close()
            raise

    def close(self):
        if self.f and not self.f.closed:
            self.f.close()

    def __enter__(self):
        return self

    def __exit__(self, *_exc):
        self.close()

    def read_block(self, blk):
        self.f.seek(blk * self.block_size)
        return self.f.read(self.block_size)

    def read_inode(self, ino):
        group = (ino - 1) // self.inodes_per_group
        idx = (ino - 1) % self.inodes_per_group
        self.f.seek(self.bgdt_offset + group * self.desc_size)
        d = self.f.read(self.desc_size)
        tbl = struct.unpack_from('<I', d, 8)[0]
        if self.is_64bit and self.desc_size >= 64:
            tbl |= struct.unpack_from('<I', d, 40)[0] << 32
        self.f.seek(tbl * self.block_size + idx * self.inode_size)
        raw = self.f.read(self.inode_size)
        mode = struct.unpack_from('<H', raw, 0x00)[0]
        size = struct.unpack_from('<I', raw, 0x04)[0]
        if stat.S_ISREG(mode):
            size |= struct.unpack_from('<I', raw, 0x6C)[0] << 32
        flags = struct.unpack_from('<I', raw, 0x20)[0]
        return {
            'ino': ino,
            'mode': mode,
            'size': size,
            'flags': flags,
            'block': raw[0x28:0x28 + 60],
        }

    def _walk_extents(self, buf):
        magic, entries, _max, depth = struct.unpack_from('<HHHH', buf, 0)
        if magic != 0xF30A:
            raise ValueError(f'Bad ext4 extent magic: {magic:#x}')
        out = []
        if depth == 0:
            for i in range(entries):
                ee_block, ee_len, ee_start_hi, ee_start_lo = struct.unpack_from('<IHHI', buf, 12 + i * 12)
                uninit = ee_len > 32768
                if uninit:
                    ee_len -= 32768
                phys = ee_start_lo | (ee_start_hi << 32)
                out.append((ee_block, ee_len, 0 if uninit else phys))
        else:
            for i in range(entries):
                _ei_block, ei_leaf_lo, ei_leaf_hi = struct.unpack_from('<IIH', buf, 12 + i * 12)
                leaf = ei_leaf_lo | (ei_leaf_hi << 32)
                out.extend(self._walk_extents(self.read_block(leaf)))
        return out

    def read_data(self, inode):
        size = inode['size']
        if stat.S_ISLNK(inode['mode']) and size <= 60 and not (inode['flags'] & 0x80000):
            return inode['block'][:size]
        bs = self.block_size
        if inode['flags'] & 0x80000:
            buf = bytearray(size)
            for log_blk, length, phys in self._walk_extents(inode['block']):
                if phys == 0:
                    continue
                dst = log_blk * bs
                if dst >= size:
                    continue
                nbytes = min(length * bs, size - dst)
                self.f.seek(phys * bs)
                buf[dst:dst + nbytes] = self.f.read(nbytes)
            return bytes(buf)

        ptrs = struct.unpack_from('<15I', inode['block'], 0)
        out = bytearray()

        def read_blocks(blk_list):
            for b in blk_list:
                if len(out) >= size:
                    return
                if b == 0:
                    out.extend(b'\x00' * bs)
                else:
                    out.extend(self.read_block(b))

        read_blocks(ptrs[:12])
        if len(out) < size and ptrs[12]:
            ind = struct.unpack(f'<{bs // 4}I', self.read_block(ptrs[12]))
            read_blocks(ind)
        if len(out) < size and ptrs[13]:
            dind = struct.unpack(f'<{bs // 4}I', self.read_block(ptrs[13]))
            for b in dind:
                if len(out) >= size:
                    break
                if b == 0:
                    out.extend(b'\x00' * bs * (bs // 4))
                else:
                    ind = struct.unpack(f'<{bs // 4}I', self.read_block(b))
                    read_blocks(ind)
        return bytes(out[:size])

    def listdir(self, inode):
        data = self.read_data(inode)
        pos = 0
        entries = []
        while pos + 8 <= len(data):
            ino, rec_len, name_len, ftype = struct.unpack_from('<IHBB', data, pos)
            if rec_len == 0:
                break
            if ino != 0:
                name = data[pos + 8:pos + 8 + name_len].decode('utf-8', 'replace')
                if name not in ('.', '..'):
                    entries.append((name, ino, ftype))
            pos += rec_len
        return entries

    def lookup(self, path):
        ino = 2
        for part in (p for p in path.strip('/').split('/') if p):
            inode = self.read_inode(ino)
            if not stat.S_ISDIR(inode['mode']):
                return None
            hit = None
            for name, child_ino, _ft in self.listdir(inode):
                if name == part:
                    hit = child_ino
                    break
            if hit is None:
                return None
            ino = hit
        return self.read_inode(ino)


def validate_elf64(data, expected_machine, label):
    """Verify data starts with a 64-bit little-endian ELF header for expected_machine."""
    if len(data) < 20:
        raise ValueError(f'{label}: too small to be a valid ELF64 file ({len(data)} bytes)')
    if data[:4] != ELF_MAGIC or data[4] != ELFCLASS64:
        raise ValueError(f'{label}: not an ELF64 binary')
    e_machine = struct.unpack_from('<H', data, 18)[0]
    if e_machine != expected_machine:
        raise ValueError(
            f'{label}: unexpected ELF machine {e_machine} (expected {expected_machine})'
        )


def add_bytes(tf, arcname, data, mode):
    if not data:
        raise ValueError(f'{arcname}: refusing to pack empty file')
    ti = tarfile.TarInfo(name=arcname)
    ti.size = len(data)
    ti.mode = mode
    ti.uid = 0
    ti.gid = 0
    ti.uname = 'root'
    ti.gname = 'root'
    ti.mtime = 0
    tf.addfile(ti, io.BytesIO(data))


def build_from_ext4(ext4_path, output_path):
    """Extract Berberis files from an ext4 system partition image into a USTAR .tar.gz."""
    with Ext4(ext4_path) as fs:
        cpuinfo_src = None
        cpuinfo_nd = None
        for cand in CPUINFO_CANDIDATES:
            nd = fs.lookup(cand)
            if nd is not None and stat.S_ISREG(nd['mode']):
                cpuinfo_src, cpuinfo_nd = cand, nd
                break
        if cpuinfo_nd is None:
            raise ValueError(f'Missing cpuinfo template (tried {", ".join(CPUINFO_CANDIDATES)})')
        cpuinfo_data = fs.read_data(cpuinfo_nd)
        cpuinfo_text = cpuinfo_data.decode('utf-8', 'replace')
        if not cpuinfo_data or 'processor' not in cpuinfo_text:
            raise ValueError(f'{cpuinfo_src}: empty or invalid cpuinfo template')

        arm64_dir_src = None
        arm64_dir_nd = None
        for cand in ARM64_LIB_DIR_CANDIDATES:
            nd = fs.lookup(cand)
            if nd is not None and stat.S_ISDIR(nd['mode']):
                arm64_dir_src, arm64_dir_nd = cand, nd
                break
        if arm64_dir_nd is None:
            raise ValueError(f'Missing ARM64 library dir (tried {", ".join(ARM64_LIB_DIR_CANDIDATES)})')

        # Collect and validate all entries before creating the output file.
        files_to_pack = []
        for src, dst, mode, machine in REQUIRED_SINGLE:
            nd = fs.lookup(src)
            if nd is None or not stat.S_ISREG(nd['mode']):
                raise ValueError(f'Missing required regular file in system image: {src}')
            data = fs.read_data(nd)
            validate_elf64(data, machine, src)
            files_to_pack.append((dst, data, mode))

        files_to_pack.append(('etc/cpuinfo.arm64.txt', cpuinfo_data, 0o644))

        arm64_entries = sorted(fs.listdir(arm64_dir_nd), key=lambda item: item[0])
        seen_libs = {}
        for name, ino, _ft in arm64_entries:
            nd = fs.read_inode(ino)
            if not stat.S_ISREG(nd['mode']):
                continue
            data = fs.read_data(nd)
            if not data:
                continue
            seen_libs[name] = data
            files_to_pack.append((f'lib64_arm64/{name}', data, 0o644))

        for req in REQUIRED_ARM64_LIBS:
            if req not in seen_libs:
                raise ValueError(f'Missing required ARM64 library: {arm64_dir_src}/{req}')
            validate_elf64(seen_libs[req], ELF_AARCH64, f'{arm64_dir_src}/{req}')

    out_dir = os.path.dirname(os.path.abspath(output_path))
    if out_dir:
        os.makedirs(out_dir, exist_ok=True)
    tmp_out = output_path + '.tmp'
    try:
        with tarfile.open(tmp_out, 'w:gz', format=tarfile.USTAR_FORMAT) as tf:
            for dst, data, mode in files_to_pack:
                add_bytes(tf, dst, data, mode)
        os.replace(tmp_out, output_path)
    finally:
        if os.path.exists(tmp_out):
            os.remove(tmp_out)

    return len(files_to_pack), len(seen_libs)


def is_ext4_image(path):
    with open(path, 'rb') as f:
        f.seek(1024 + 0x38)
        raw = f.read(2)
    return len(raw) == 2 and struct.unpack('<H', raw)[0] == 0xEF53


def is_gpt_image(path):
    with open(path, 'rb') as f:
        f.seek(512)
        return f.read(8) == b'EFI PART'


def extract_logical_system(gpt_path, dst_path):
    with open(gpt_path, 'rb') as f:
        parts = lp_extract.gpt(f)
        sup = parts.get('super') or parts.get('super_a')
        if not sup:
            raise ValueError(f'No super partition found in GPT image: {gpt_path}')
        _ver, lps = lp_extract.lp(f, sup[0])
        ranges = lps.get('system') or lps.get('system_a')
        if not ranges:
            raise ValueError(f'No logical system partition found in super: {gpt_path}')
        with open(dst_path, 'wb') as out:
            for off, size in ranges:
                if off is None:
                    out.seek(size, os.SEEK_CUR)
                    continue
                f.seek(off)
                left = size
                while left:
                    chunk = f.read(min(left, 64 << 20))
                    if not chunk:
                        raise IOError(f'Unexpected EOF reading {gpt_path}')
                    out.write(chunk)
                    left -= len(chunk)
            out.truncate()


def extract_system_img_from_zip(zip_path, dst_path):
    with zipfile.ZipFile(zip_path, 'r') as zf:
        candidates = [n for n in zf.namelist() if n.endswith('/system.img') or n == 'system.img']
        if not candidates:
            raise ValueError(f'No system.img entry found in zip: {zip_path}')
        member = candidates[0]
        print(f'Extracting {member} from {zip_path} ...')
        with zf.open(member, 'r') as src, open(dst_path, 'wb') as dst:
            while True:
                chunk = src.read(16 << 20)
                if not chunk:
                    break
                dst.write(chunk)


def download_file(url, dst_path):
    print(f'Downloading {url} ...')
    req = urllib.request.Request(url, headers={'User-Agent': 'project-dessert-x86-make-berberis17'})
    with urllib.request.urlopen(req) as resp, open(dst_path, 'wb') as out:
        total = int(resp.headers.get('Content-Length') or 0)
        done = 0
        last_pct = -1
        while True:
            chunk = resp.read(8 << 20)
            if not chunk:
                break
            out.write(chunk)
            done += len(chunk)
            if total > 0:
                pct = done * 100 // total
                if pct >= last_pct + 5 or pct == 100:
                    last_pct = pct
                    print(f'  {pct:3d}% ({done // (1 << 20)} / {total // (1 << 20)} MiB)', flush=True)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        while True:
            chunk = f.read(1 << 20)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def parse_args(argv=None):
    p = argparse.ArgumentParser(
        description='Build berberis17.tar.gz from Google\'s public Android 17 emulator image.',
    )
    src = p.add_mutually_exclusive_group()
    src.add_argument('--download', action='store_true',
                     help='Download the public Android 17 Google APIs x86_64 emulator zip.')
    src.add_argument('--input', metavar='PATH',
                     help='Local emulator .zip, raw GPT system.img, or ext4 system.img.')
    p.add_argument('--url', default=DEFAULT_URL,
                   help='Override download URL when using --download.')
    p.add_argument('--output', default=DEFAULT_OUTPUT, metavar='PATH',
                   help=f'Output bundle path (default: {DEFAULT_OUTPUT}).')
    p.add_argument('--dry-run', action='store_true',
                   help='Show source, output, and required files without modifying anything.')
    args = p.parse_args(argv)
    if not (args.download or args.input or args.dry_run):
        p.error('specify --download, --input PATH, or --dry-run')
    return args


def main(argv=None):
    args = parse_args(argv)
    if args.dry_run:
        source = args.input if args.input else args.url
        print(f'Source: {source}')
        print(f'Output: {args.output}')
        print('Required files:')
        for src, dst, mode, _machine in REQUIRED_SINGLE:
            print(f'  {src} -> {dst} ({oct(mode)})')
        print(f'  {" or ".join(CPUINFO_CANDIDATES)} -> etc/cpuinfo.arm64.txt (0o644)')
        print(f'  {" or ".join(ARM64_LIB_DIR_CANDIDATES)}/* -> lib64_arm64/* (0o644; must include {", ".join(REQUIRED_ARM64_LIBS)})')
        print('(dry run: nothing changed)')
        return 0

    with tempfile.TemporaryDirectory(prefix='berberis17-') as tmpdir:
        src_path = args.input
        if args.download:
            src_path = os.path.join(tmpdir, 'emulator.zip')
            download_file(args.url, src_path)

        if not os.path.isfile(src_path):
            print(f'error: input file not found: {src_path}', file=sys.stderr)
            return 1

        if zipfile.is_zipfile(src_path):
            disk_img = os.path.join(tmpdir, 'disk_system.img')
            extract_system_img_from_zip(src_path, disk_img)
        else:
            disk_img = src_path

        if is_ext4_image(disk_img):
            ext4_img = disk_img
        elif is_gpt_image(disk_img):
            ext4_img = os.path.join(tmpdir, 'system_ext4.img')
            print('Extracting logical system partition from GPT/super ...')
            extract_logical_system(disk_img, ext4_img)
        else:
            print(f'error: unsupported image format (expected zip, GPT/super, or ext4): {src_path}',
                  file=sys.stderr)
            return 1

        total_files, lib_count = build_from_ext4(ext4_img, args.output)

    digest = sha256_file(args.output)
    size_mb = os.path.getsize(args.output) / (1 << 20)
    print(f'Wrote {args.output} ({size_mb:.1f} MiB, {total_files} files incl. {lib_count} ARM64 libs)')
    print(f'SHA-256: {digest}')
    print('Copy it to dessert/berberis17.tar.gz on your USB stick or DESSERTSYS partition and reboot.')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
