#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C.UTF-8
export LANG=C.UTF-8

WORK_DIR="${WORK_DIR:-/work}"
OUT_DIR="${WORK_DIR}/out"
JOBS="${BUILD_JOBS:-$(nproc)}"
KVER="${KERNEL_VERSION:-}"

mkdir -p "$WORK_DIR" "$OUT_DIR"

log() {
    printf '[%s] [kernel-znver1] %s\n' "$(date -u +%H:%M:%S)" "$*"
}

log "=== 1. Installing kernel build dependencies & Debian Trixie baseline config ==="
apt-get update
apt-get install -y --no-install-recommends \
    build-essential bc bison flex libssl-dev libelf-dev libdw-dev debhelper kmod cpio rsync \
    zstd xz-utils curl ca-certificates python3 dpkg-dev devscripts git \
    linux-image-amd64

if [[ -z "$KVER" ]]; then
    KVER="$(curl -fsSL https://www.kernel.org/releases.json | python3 -c '
import json, sys
for r in json.load(sys.stdin)["releases"]:
    if r["version"].startswith("6.18."):
        print(r["version"])
        break
')"
fi
[[ -n "$KVER" ]] || { echo "ERROR: Could not resolve Linux 6.18.x LTS version" >&2; exit 1; }
LOCALVER="-lmde-znver1"
KREL="${KVER}${LOCALVER}"
PKGVER="${KVER}-1+c0zn1"
TARBALL_URL="https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-${KVER}.tar.xz"
log "Target kernel: ${KREL} (pkg version: ${PKGVER})"

log "=== 2. Downloading & extracting Linux ${KVER} ==="
cd "$WORK_DIR"
curl -fsSL -o "linux-${KVER}.tar.xz" "$TARBALL_URL"
rm -rf "linux-${KVER}"
tar -xf "linux-${KVER}.tar.xz"
rm -f "linux-${KVER}.tar.xz"
cd "linux-${KVER}"

log "=== 3. Applying Debian Trixie baseline .config + Zen 1 Desktop/Gaming tuning ==="
BASE_CFG="$(ls -1 /boot/config-* | sort -V | tail -n 1)"
test -f "$BASE_CFG"
cp -f "$BASE_CFG" .config

# Safely patch arch/x86/Makefile BEFORE -mno-sse/-mno-avx so kernel FPU rules remain 100% intact
python3 - <<'PY'
p = "arch/x86/Makefile"
txt = open(p).read()
new_txt = txt.replace("-march=x86-64 -mtune=generic", "-march=znver1 -mtune=znver1")
if new_txt == txt:
    # Fallback: replace standalone -mtune=generic / -march=x86-64 in 64-bit KBUILD_CFLAGS
    new_txt = txt.replace("-mtune=generic", "-march=znver1 -mtune=znver1")
assert "znver1" in new_txt, "Failed to inject -march=znver1 into arch/x86/Makefile"
open(p, "w").write(new_txt)
PY
grep -n "znver1" arch/x86/Makefile | head -n 5

# Clear Debian signing keys, disable debug bloat, enable Zen 1 + Desktop/Gaming optimizations
./scripts/config \
    --set-str SYSTEM_TRUSTED_KEYS "" \
    --set-str SYSTEM_REVOCATION_KEYS "" \
    --disable MODULE_SIG \
    --disable MODULE_SIG_ALL \
    --disable DEBUG_INFO \
    --disable DEBUG_INFO_BTF \
    --disable DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT \
    --disable DEBUG_INFO_DWARF4 \
    --disable DEBUG_INFO_DWARF5 \
    --enable DEBUG_INFO_NONE \
    --enable CC_OPTIMIZE_FOR_PERFORMANCE \
    --disable PREEMPT_NONE \
    --disable PREEMPT_VOLUNTARY \
    --enable PREEMPT \
    --enable PREEMPT_DYNAMIC \
    --disable HZ_100 \
    --disable HZ_250 \
    --disable HZ_300 \
    --enable HZ_1000 \
    --enable NO_HZ_IDLE \
    --enable NTSYNC \
    --enable BTRFS_FS \
    --enable ZRAM \
    --enable ZRAM_DEF_COMP_ZSTD \
    --enable CRYPTO_CRC32C_INTEL \
    --enable CRYPTO_SHA256_SSSE3 \
    --enable CRYPTO_SHA1_SSSE3 \
    --enable LRU_GEN \
    --enable LRU_GEN_ENABLED \
    --enable TRANSPARENT_HUGEPAGE_MADVISE \
    --enable TCP_CONG_BBR \
    --enable DEFAULT_BBR \
    --enable NET_SCH_FQ \
    --disable MODULE_COMPRESS_NONE \
    --disable MODULE_COMPRESS_XZ \
    --disable MODULE_COMPRESS_GZIP \
    --enable MODULE_COMPRESS_ZSTD \
    --disable INFINIBAND \
    --disable ISDN \
    --disable XEN \
    --disable HYPERV \
    --disable VMWARE_BALLOON

make olddefconfig

log "=== Verifying key Kconfig options ==="
for opt in CONFIG_PREEMPT=y CONFIG_HZ_1000=y CONFIG_NTSYNC=y CONFIG_BTRFS_FS=y CONFIG_DEFAULT_BBR=y CONFIG_LRU_GEN_ENABLED=y; do
    grep -qx "$opt" .config || { echo "ERROR: Missing expected config option: $opt" >&2; exit 1; }
    echo "  OK: $opt"
done

log "=== 4. Building Debian kernel packages (make -j${JOBS} bindeb-pkg) ==="
make -j"$JOBS" bindeb-pkg \
    LOCALVERSION="$LOCALVER" \
    KDEB_PKGVERSION="$PKGVER" \
    KDEB_COMPRESS=xz

IMG_DEB="$(ls -1 "${WORK_DIR}/linux-image-${KREL}_${PKGVER}_amd64.deb" | head -n 1)"
HDR_DEB="$(ls -1 "${WORK_DIR}/linux-headers-${KREL}_${PKGVER}_amd64.deb" | head -n 1)"
test -f "$IMG_DEB"
test -f "$HDR_DEB"
cp -f "$IMG_DEB" "$HDR_DEB" "$OUT_DIR/"

log "=== 5. Building meta-packages (linux-image-lmde-znver1 + linux-headers-lmde-znver1) ==="
build_meta() {
    local name="$1"
    local dep="$2"
    local desc="$3"
    local mdir="${WORK_DIR}/meta_${name}"
    rm -rf "$mdir"
    mkdir -p "${mdir}/DEBIAN"
    cat > "${mdir}/DEBIAN/control" <<EOF
Package: ${name}
Version: ${PKGVER}
Architecture: amd64
Maintainer: LMDE znver1 Project <https://github.com/GamingTux/lmde-znver1>
Depends: ${dep} (= ${PKGVER})
Section: kernel
Priority: optional
Description: ${desc} (meta-package)
 Tracks the latest LMDE 7 amd64 -march=znver1 desktop kernel (${KREL}).
EOF
    dpkg-deb -Zxz -z9 --root-owner-group -b "$mdir" "${OUT_DIR}/${name}_${PKGVER}_amd64.deb"
}

build_meta "linux-image-lmde-znver1" "linux-image-${KREL}" "LMDE 7 znver1 Linux kernel image"
build_meta "linux-headers-lmde-znver1" "linux-headers-${KREL}" "LMDE 7 znver1 Linux kernel headers"

log "=== 6. NVIDIA Open DKMS Compile Verification Gate (${KREL}) ==="
curl -fsSL -o /tmp/cuda-keyring.deb https://developer.download.nvidia.com/compute/cuda/repos/debian13/x86_64/cuda-keyring_1.1-1_all.deb
dpkg -i /tmp/cuda-keyring.deb
rm -f /tmp/cuda-keyring.deb
apt-get update
dpkg -i "$HDR_DEB" || apt-get install -f -y
apt-get install -y --no-install-recommends dkms nvidia-kernel-open-dkms

NV_VER="$(ls -1d /usr/src/nvidia-* | head -n 1 | sed 's|.*/nvidia-||')"
test -n "$NV_VER"
log "Building nvidia/${NV_VER} DKMS module against ${KREL}..."
dkms build -m nvidia -v "$NV_VER" -k "$KREL"
dkms status | grep -q "nvidia/${NV_VER}, ${KREL}"
log "PASS: nvidia/${NV_VER} DKMS compiled cleanly against ${KREL}!"

(cd "$OUT_DIR" && sha256sum *.deb > SHA256SUMS.txt)
printf '%s\n' "$KVER" > "${OUT_DIR}/kernel_ver.txt"
printf '%s\n' "$PKGVER" > "${OUT_DIR}/pkg_ver.txt"
ls -lh "$OUT_DIR"
log "SUCCESS: Built & NVIDIA-DKMS-verified Linux ${KREL}!"
