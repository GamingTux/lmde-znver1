# LMDE 7 (gigi) `amd64` — AMD Zen 1 (`-march=znver1`) APT Repository

Curated high-impact LMDE 7 / Debian 13 Trixie (`amd64`) packages rebuilt with each package's **original Debian upstream build parameters** plus **`-march=znver1 -mtune=znver1`** (AVX2, FMA, BMI1/2, F16C, AES-NI, SHA-NI, ADX) — no blind compiler flag overrides — plus a drop-in ABI-compatible **`zlib-ng` (`--zlib-compat`, AVX2/PCLMULQDQ)** replacement for `zlib1g`.

## Equal-700 Security Model
All packages use the `+c0zn1` version suffix (`+b* < +c0zn1 < +deb13u*`) together with `Pin-Priority: 700`. Newer Debian Trixie security updates therefore **always win immediately**, while daily CI checks automatically rebuild updated packages.

## Quick Setup (LMDE 7 on AMD Zen 1+ CPUs)
```bash
curl -fsSL https://raw.githubusercontent.com/GamingTux/lmde-znver1/main/setup-lmde-znver1.sh | sudo bash
sudo apt upgrade
```
