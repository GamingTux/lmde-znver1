#!/usr/bin/env python3
"""Verify drop-in zlib-ng .deb (amd64 or i386) ABI symbol/version parity against stock Debian zlib1g."""
import os
import re
import subprocess
import sys
import tempfile


def extract_so(deb_path, dest_dir):
    subprocess.run(["dpkg-deb", "-x", deb_path, dest_dir], check=True)
    for dp, _, fns in os.walk(dest_dir):
        for fn in sorted(fns):
            fp = os.path.join(dp, fn)
            if re.match(r"^libz\.so\.1\.\d+", fn) and os.path.isfile(fp) and not os.path.islink(fp):
                return fp
    raise RuntimeError(f"libz.so.1.* not found in {deb_path}")


def exported_symbols(so_path):
    out = subprocess.check_output(["readelf", "--dyn-syms", "-W", so_path], text=True)
    names = set()
    versioned = set()
    for line in out.splitlines():
        parts = line.split()
        if len(parts) < 8 or not parts[0].endswith(":"):
            continue
        bind, ndx = parts[4], parts[6]
        if bind not in ("GLOBAL", "WEAK") or ndx == "UND":
            continue
        raw = parts[7]
        # GNU ld emits redundant ABS dummy symbols for version labels (e.g. ZLIB_1.2.0@ZLIB_1.2.0);
        # real version-node parity is verified via get_verdefs() + versioned symbols.
        if ndx == "ABS" and raw.startswith("ZLIB_"):
            continue
        if "@" in raw:
            base, ver = raw.split("@", 1)
            ver = ver.lstrip("@")
            names.add(base)
            versioned.add(f"{base}@{ver}")
        else:
            names.add(raw)
    return names, versioned


def get_verdefs(so_path):
    out = subprocess.check_output(["readelf", "-V", "-W", so_path], text=True)
    return set(re.findall(r"Name:\s*(ZLIB_[0-9.]+)", out))


def get_elf_class(so_path):
    out = subprocess.check_output(["readelf", "-h", so_path], text=True)
    m = re.search(r"Class:\s*(\S+)", out)
    return m.group(1) if m else "UNKNOWN"


def main():
    if len(sys.argv) != 3:
        sys.exit(f"Usage: {sys.argv[0]} <new_zlib1g.deb> <stock_zlib1g.deb>")
    new_deb, stock_deb = sys.argv[1], sys.argv[2]

    with tempfile.TemporaryDirectory() as tmp:
        new_so = extract_so(new_deb, os.path.join(tmp, "new"))
        stock_so = extract_so(stock_deb, os.path.join(tmp, "stock"))

        new_cls = get_elf_class(new_so)
        stock_cls = get_elf_class(stock_so)
        if new_cls != stock_cls:
            sys.exit(f"ERROR: ELF class mismatch: new={new_cls} vs stock={stock_cls}")

        dyn = subprocess.check_output(["readelf", "-d", "-W", new_so], text=True)
        if "[libz.so.1]" not in dyn:
            sys.exit(f"ERROR: SONAME is not libz.so.1 in {new_so}")

        stock_names, stock_ver = exported_symbols(stock_so)
        new_names, new_ver = exported_symbols(new_so)
        missing_names = sorted(stock_names - new_names)
        missing_ver = sorted(stock_ver - new_ver)
        if missing_names:
            sys.exit(f"ERROR: Missing {len(missing_names)} stock symbols: {missing_names[:20]}")
        if missing_ver:
            sys.exit(f"ERROR: Missing {len(missing_ver)} versioned symbols: {missing_ver[:20]}")

        stock_vd = get_verdefs(stock_so)
        new_vd = get_verdefs(new_so)
        missing_vd = sorted(stock_vd - new_vd)
        if missing_vd:
            sys.exit(f"ERROR: Missing {len(missing_vd)} ZLIB version definitions: {missing_vd}")

        print(
            f"OK [{new_cls}]: 100% ABI parity "
            f"({len(stock_names)} symbols, {len(stock_ver)} versioned, {len(stock_vd)} ZLIB_* verdefs)."
        )

        if new_cls == "ELF64":
            env = os.environ.copy()
            env["LD_PRELOAD"] = new_so
            smoke = (
                "import zlib, gzip; "
                "assert zlib.crc32(b'123456789') == 0xcbf43926; "
                "assert zlib.adler32(b'Wikipedia') == 0x11e60398; "
                "d = b'LMDE7-znver1-smoke-' * 50000; "
                "assert zlib.decompress(zlib.compress(d, 6)) == d; "
                "assert gzip.decompress(gzip.compress(d)) == d; "
                "print('OK [ELF64]: LD_PRELOAD Python zlib/gzip/CRC32/Adler32 smoke test passed.')"
            )
            subprocess.run([sys.executable, "-c", smoke], env=env, check=True)


if __name__ == "__main__":
    main()
