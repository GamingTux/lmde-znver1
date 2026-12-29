#!/usr/bin/env python3
"""Verify drop-in zlib-ng .deb ABI symbol/version parity against stock Debian zlib1g."""
import os
import re
import subprocess
import sys
import tempfile


def extract_so(deb_path, dest_dir):
    subprocess.run(["dpkg-deb", "-x", deb_path, dest_dir], check=True)
    libdir = os.path.join(dest_dir, "usr", "lib", "x86_64-linux-gnu")
    for name in sorted(os.listdir(libdir)):
        if re.match(r"^libz\.so\.1\.\d+", name):
            p = os.path.join(libdir, name)
            if os.path.isfile(p) and not os.path.islink(p):
                return p
    raise RuntimeError(f"libz.so.1.* not found in {deb_path}")


def exported_symbols(so_path):
    out = subprocess.check_output(["readelf", "-Ws", "--wide", so_path], text=True)
    syms = set()
    for line in out.splitlines():
        parts = line.split()
        if len(parts) < 8:
            continue
        if parts[4] not in ("GLOBAL", "WEAK"):
            continue
        if parts[6] == "UND":
            continue
        sym = parts[7]
        if sym.startswith("_") and not sym.startswith("z_"):
            continue
        syms.add(sym)
    return syms


def main():
    if len(sys.argv) != 3:
        sys.exit(f"Usage: {sys.argv[0]} <new_zlib1g.deb> <stock_zlib1g.deb>")
    new_deb, stock_deb = sys.argv[1], sys.argv[2]

    with tempfile.TemporaryDirectory() as tmp:
        new_so = extract_so(new_deb, os.path.join(tmp, "new"))
        stock_so = extract_so(stock_deb, os.path.join(tmp, "stock"))

        stock_syms = exported_symbols(stock_so)
        new_syms = exported_symbols(new_so)
        missing = sorted(stock_syms - new_syms)
        if missing:
            sys.exit(f"ERROR: Missing {len(missing)} stock zlib1g symbols: {missing[:20]}")
        print(f"OK: 100% symbol/version parity ({len(stock_syms)} stock symbols present).")

        env = os.environ.copy()
        env["LD_PRELOAD"] = new_so
        smoke = (
            "import zlib, gzip; "
            "d = b'LMDE7-znver1-smoke-' * 50000; "
            "assert zlib.decompress(zlib.compress(d, 6)) == d; "
            "assert gzip.decompress(gzip.compress(d)) == d; "
            "print('OK: LD_PRELOAD Python zlib/gzip smoke test passed.')"
        )
        subprocess.run([sys.executable, "-c", smoke], env=env, check=True)


if __name__ == "__main__":
    main()
