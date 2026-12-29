#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C.UTF-8
export LANG=C.UTF-8

WORK_DIR="${WORK_DIR:-/work}"
OUT_DIR="${WORK_DIR}/out"
JOBS="${BUILD_JOBS:-$(nproc)}"
DEB_VER="${KERNEL_VERSION:-}"

mkdir -p "$WORK_DIR" "$OUT_DIR"

log() {
    printf '[%s] [kernel-znver1] %s\n' "$(date -u +%H:%M:%S)" "$*"
}

log "=== 1. Configuring Debian trixie-backports & installing build dependencies ==="
cat > /etc/apt/sources.list.d/trixie-backports.list <<'EOF'
deb http://deb.debian.org/debian trixie-backports main contrib non-free non-free-firmware
EOF
apt-get update
apt-get install -y --no-install-recommends \
    build-essential bc bison flex libssl-dev libelf-dev libdw-dev debhelper kmod cpio rsync \
    zstd xz-utils curl ca-certificates python3 dpkg-dev devscripts git

if [[ -z "$DEB_VER" ]]; then
    DEB_VER="$(apt-cache show linux-image-amd64 | python3 -c '
import subprocess, sys
best = ""
for line in sys.stdin:
    if line.startswith("Version: "):
        v = line.split(":", 1)[1].strip()
        if "~bpo13" not in v:
            continue
        if not best or subprocess.run(["dpkg", "--compare-versions", v, "gt", best]).returncode == 0:
            best = v
print(best)
')"
fi
[[ -n "$DEB_VER" ]] || { echo "ERROR: Could not resolve Debian trixie-backports linux version" >&2; exit 1; }
KVER="${DEB_VER%%-*}"
KSERIES="$(printf '%s' "$KVER" | cut -d. -f1,2)"
LOCALVER="-lmde-znver1"
PKGVER="${DEB_VER}+c0zn1"
log "Target Debian backports kernel: ${DEB_VER} (series ${KSERIES}, pkg version: ${PKGVER})"

log "=== 2. Installing & extracting Debian linux-source-${KSERIES} + linux-config-${KSERIES} ==="
apt-get install -y --no-install-recommends -t trixie-backports \
    "linux-source-${KSERIES}=${DEB_VER}" \
    "linux-config-${KSERIES}=${DEB_VER}"

SRC_TAR="/usr/src/linux-source-${KSERIES}.tar.xz"
test -f "$SRC_TAR"
rm -rf "${WORK_DIR}/src"
mkdir -p "${WORK_DIR}/src"
tar -xf "$SRC_TAR" -C "${WORK_DIR}/src" --strip-components=1
cd "${WORK_DIR}/src"

log "=== 3. Applying official Debian ${KSERIES} .config + Zen 1 Desktop/Gaming tuning ==="
CFG_FILE="$(find "/usr/src/linux-config-${KSERIES}" -maxdepth 2 -type f -name 'config.amd64_none_amd64*' | sort | head -n 1)"
test -n "$CFG_FILE" && test -f "$CFG_FILE"
log "Using official Debian config: ${CFG_FILE}"
if [[ "$CFG_FILE" == *.xz ]]; then
    xz -dc "$CFG_FILE" > .config
else
    cp -f "$CFG_FILE" .config
fi
test -s .config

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
    --disable X86_NATIVE_CPU \
    --enable CC_OPTIMIZE_FOR_PERFORMANCE \
    --disable PREEMPT_NONE \
    --disable PREEMPT_VOLUNTARY \
    --disable PREEMPT_LAZY \
    --disable PREEMPT_RT \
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
    --disable DEFAULT_CUBIC \
    --disable DEFAULT_RENO \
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
KREL="$(make -s kernelrelease LOCALVERSION="$LOCALVER")"
[[ -n "$KREL" ]] || { echo "ERROR: Could not determine kernelrelease" >&2; exit 1; }
log "Resolved KERNELRELEASE: ${KREL}"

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
printf '%s\n' "$KREL" > "${OUT_DIR}/kernel_ver.txt"
printf '%s\n' "$PKGVER" > "${OUT_DIR}/pkg_ver.txt"
ls -lh "$OUT_DIR"
log "SUCCESS: Built & NVIDIA-DKMS-verified Linux ${KREL}!"
