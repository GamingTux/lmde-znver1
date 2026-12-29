#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C.UTF-8
export LANG=C.UTF-8

WORK_DIR="${WORK_DIR:-/work}"
OUT_DIR="${WORK_DIR}/out"
REPO_DIR="${REPO_DIR:-/repo}"
ZLIB_NG_TAG="${ZLIB_NG_TAG:-2.2.5}"
JOBS="${BUILD_JOBS:-$(nproc)}"

mkdir -p "$WORK_DIR" "$OUT_DIR"

log() {
    printf '[%s] [zlib-ng-znver1] %s\n' "$(date -u +%H:%M:%S)" "$*"
}

log "=== 1. Installing Clang-19, LLD-19, CMake, Ninja, i386 multilib & packaging tools ==="
dpkg --add-architecture i386
apt-get update
apt-get install -y --no-install-recommends \
    clang-19 lld-19 llvm-19 libclang-rt-19-dev \
    gcc-multilib libc6-dev-i386 \
    cmake ninja-build dpkg-dev devscripts binutils \
    git curl ca-certificates python3 gzip zlib1g zlib1g-dev xz-utils

CC_BIN="/usr/bin/clang-19"
PROFDATA_BIN="/usr/bin/llvm-profdata-19"
log "Toolchain: $("$CC_BIN" --version | head -n 1)"

log "=== 2. Resolving Debian Trixie stock zlib1g version ==="
STOCK_DIR="${WORK_DIR}/stock"
mkdir -p "$STOCK_DIR"
STOCK_VER="$(apt-cache policy zlib1g | awk '/Candidate:/{print $2; exit}')"
[[ -n "$STOCK_VER" && "$STOCK_VER" != "(none)" ]] || { echo "ERROR: Could not resolve stock zlib1g version" >&2; exit 1; }
TARGET_VER="${STOCK_VER}+c0zn1"
log "Stock Debian zlib1g=${STOCK_VER} -> Target Equal-700 version=${TARGET_VER}"

(cd "$STOCK_DIR" && apt-get download "zlib1g:amd64=${STOCK_VER}" "zlib1g-dev:amd64=${STOCK_VER}" "zlib1g:i386=${STOCK_VER}")
STOCK_ZLIB_DEB="$(ls -1 "${STOCK_DIR}"/zlib1g_*_amd64.deb | head -n 1)"
STOCK_DEV_DEB="$(ls -1 "${STOCK_DIR}"/zlib1g-dev_*_amd64.deb | head -n 1)"
STOCK_ZLIB_I386_DEB="$(ls -1 "${STOCK_DIR}"/zlib1g_*_i386.deb | head -n 1)"
mkdir -p "${STOCK_DIR}/ctrl_rt" "${STOCK_DIR}/ctrl_dev" "${STOCK_DIR}/ctrl_i386"
dpkg-deb -e "$STOCK_ZLIB_DEB" "${STOCK_DIR}/ctrl_rt"
dpkg-deb -e "$STOCK_DEV_DEB" "${STOCK_DIR}/ctrl_dev"
dpkg-deb -e "$STOCK_ZLIB_I386_DEB" "${STOCK_DIR}/ctrl_i386"

log "=== 3. Fetching zlib-ng ${ZLIB_NG_TAG} source ==="
SRC_DIR="${WORK_DIR}/zlib-ng"
rm -rf "$SRC_DIR"
if ! git clone --depth 1 --branch "$ZLIB_NG_TAG" https://github.com/zlib-ng/zlib-ng.git "$SRC_DIR" 2>/dev/null; then
    ZLIB_NG_TAG="$(curl -fsSL https://api.github.com/repos/zlib-ng/zlib-ng/releases/latest | python3 -c 'import json,sys; print(json.load(sys.stdin)["tag_name"])')"
    git clone --depth 1 --branch "$ZLIB_NG_TAG" https://github.com/zlib-ng/zlib-ng.git "$SRC_DIR"
fi

BASE_CFLAGS="-O3 -march=znver1 -mtune=znver1"
BASE_LDFLAGS="-fuse-ld=lld -Wl,-O2 -Wl,-z,relro -Wl,-z,now"

COMMON_CMAKE=(
    -G Ninja
    -DCMAKE_C_COMPILER="$CC_BIN"
    -DCMAKE_INSTALL_PREFIX=/usr
    -DCMAKE_INSTALL_LIBDIR=lib/x86_64-linux-gnu
    -DZLIB_COMPAT=ON
    -DZLIB_ENABLE_TESTS=ON
    -DWITH_GTEST=OFF
    -DWITH_NATIVE_INSTRUCTIONS=OFF
    -DWITH_OPTIM=ON
    -DWITH_AVX2=ON
    -DWITH_PCLMULQDQ=ON
    -DWITH_SSE42=ON
    -DWITH_SSSE3=ON
)

log "=== 4. Pass 1 — IR-PGO instrumented build + ctest + deflate/inflate training ==="
PGO_DIR="${WORK_DIR}/pgo_data"
B1_DIR="${WORK_DIR}/build_pgo1"
rm -rf "$PGO_DIR" "$B1_DIR"
mkdir -p "$PGO_DIR" "$B1_DIR"

cmake -S "$SRC_DIR" -B "$B1_DIR" "${COMMON_CMAKE[@]}" \
    -DBUILD_SHARED_LIBS=ON \
    -DCMAKE_C_FLAGS="${BASE_CFLAGS} -fprofile-generate=${PGO_DIR}" \
    -DCMAKE_SHARED_LINKER_FLAGS="${BASE_LDFLAGS} -fprofile-generate=${PGO_DIR}" \
    -DCMAKE_EXE_LINKER_FLAGS="${BASE_LDFLAGS} -fprofile-generate=${PGO_DIR}"
cmake --build "$B1_DIR" -j"$JOBS"
LLVM_PROFILE_FILE="${PGO_DIR}/ctest_%p_%m.profraw" ctest --test-dir "$B1_DIR" --output-on-failure -j"$JOBS"

LLVM_PROFILE_FILE="${PGO_DIR}/train_%p_%m.profraw" LD_LIBRARY_PATH="$B1_DIR" python3 - <<'PYTRAIN'
import gzip, zlib
text_chunk = (b"LMDE 7 amd64 AMD Ryzen Zen1 znver1 Btrfs zstd Cinnamon Firefox " * 12000)
bin_chunk = bytes((i * 131 + 17) & 0xFF for i in range(512 * 1024))
for payload in (text_chunk, bin_chunk, text_chunk[:200000] + bin_chunk[:200000]):
    for lvl in (1, 3, 6, 9):
        c = zlib.compress(payload, lvl)
        assert zlib.decompress(c) == payload
    g = gzip.compress(payload, compresslevel=6)
    assert gzip.decompress(g) == payload
    for _ in range(12):
        zlib.crc32(payload)
        zlib.adler32(payload)
print("PGO training workload completed cleanly.")
PYTRAIN

"$PROFDATA_BIN" merge -output "${PGO_DIR}/merged.profdata" "${PGO_DIR}"/*.profraw
test -s "${PGO_DIR}/merged.profdata"

log "=== 5. Pass 2 — Final FullLTO + PGO shared libz.so.1 + ctest ==="
B2_DIR="${WORK_DIR}/build_final"
STAGE_SHARED="${WORK_DIR}/stage_shared"
rm -rf "$B2_DIR" "$STAGE_SHARED"
mkdir -p "$B2_DIR" "$STAGE_SHARED"

cmake -S "$SRC_DIR" -B "$B2_DIR" "${COMMON_CMAKE[@]}" \
    -DBUILD_SHARED_LIBS=ON \
    -DCMAKE_C_FLAGS="${BASE_CFLAGS} -flto=full -fprofile-use=${PGO_DIR}/merged.profdata -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date" \
    -DCMAKE_SHARED_LINKER_FLAGS="${BASE_LDFLAGS} -flto=full -Wl,--lto-O3 -Wl,-plugin-opt=mcpu=znver1 -fprofile-use=${PGO_DIR}/merged.profdata" \
    -DCMAKE_EXE_LINKER_FLAGS="${BASE_LDFLAGS} -flto=full -Wl,--lto-O3 -Wl,-plugin-opt=mcpu=znver1 -fprofile-use=${PGO_DIR}/merged.profdata"
cmake --build "$B2_DIR" -j"$JOBS"
ctest --test-dir "$B2_DIR" --output-on-failure -j"$JOBS"
DESTDIR="$STAGE_SHARED" cmake --install "$B2_DIR"

log "=== 6. Static libz.a (non-LTO, GCC/Clang linkable) ==="
BSTATIC_DIR="${WORK_DIR}/build_static"
STAGE_STATIC="${WORK_DIR}/stage_static"
rm -rf "$BSTATIC_DIR" "$STAGE_STATIC"
cmake -S "$SRC_DIR" -B "$BSTATIC_DIR" "${COMMON_CMAKE[@]}" \
    -DZLIB_ENABLE_TESTS=OFF \
    -DBUILD_SHARED_LIBS=OFF \
    -DCMAKE_C_FLAGS="${BASE_CFLAGS} -fPIC -fprofile-use=${PGO_DIR}/merged.profdata -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date"
cmake --build "$BSTATIC_DIR" -j"$JOBS"
DESTDIR="$STAGE_STATIC" cmake --install "$BSTATIC_DIR"

log "=== 7. Packaging zlib1g & zlib1g-dev (${TARGET_VER}) ==="
PKG_RT="${WORK_DIR}/pkg_zlib1g"
PKG_DEV="${WORK_DIR}/pkg_zlib1g_dev"
rm -rf "$PKG_RT" "$PKG_DEV"
mkdir -p "${PKG_RT}/DEBIAN" "${PKG_RT}/usr/lib/x86_64-linux-gnu" "${PKG_RT}/usr/share/doc/zlib1g"
mkdir -p "${PKG_DEV}/DEBIAN" "${PKG_DEV}/usr/lib/x86_64-linux-gnu/pkgconfig" "${PKG_DEV}/usr/include" "${PKG_DEV}/usr/share/doc/zlib1g-dev"

BUILT_SO="$(find "${STAGE_SHARED}/usr/lib/x86_64-linux-gnu" -maxdepth 1 -type f -name 'libz.so.1.*' | head -n 1)"
test -f "$BUILT_SO"
BUILT_SO_NAME="$(basename "$BUILT_SO")"
cp -a "$BUILT_SO" "${PKG_RT}/usr/lib/x86_64-linux-gnu/${BUILT_SO_NAME}"
strip --strip-unneeded "${PKG_RT}/usr/lib/x86_64-linux-gnu/${BUILT_SO_NAME}"
ln -sf "${BUILT_SO_NAME}" "${PKG_RT}/usr/lib/x86_64-linux-gnu/libz.so.1"
cp -f "${SRC_DIR}/LICENSE.md" "${PKG_RT}/usr/share/doc/zlib1g/copyright"

for meta in shlibs symbols triggers; do
    [[ -f "${STOCK_DIR}/ctrl_rt/${meta}" ]] && cp -f "${STOCK_DIR}/ctrl_rt/${meta}" "${PKG_RT}/DEBIAN/${meta}"
done

INST_KB_RT="$(du -sk "${PKG_RT}/usr" | awk '{print $1}')"
cat > "${PKG_RT}/DEBIAN/control" <<EOF
Package: zlib1g
Source: zlib
Version: ${TARGET_VER}
Architecture: amd64
Multi-Arch: same
Maintainer: LMDE znver1 Project <https://github.com/GamingTux/lmde-znver1>
Installed-Size: ${INST_KB_RT}
Depends: libc6 (>= 2.14)
Breaks: libxml2 (<< 2.7.6.dfsg-2), texlive-binaries (<< 2009-12)
Conflicts: zlib1 (<= 1:1.0.4-7)
Section: libs
Priority: optional
Homepage: https://github.com/zlib-ng/zlib-ng
Description: compression library - runtime (zlib-ng ${ZLIB_NG_TAG} znver1 compat)
 Drop-in ABI-compatible zlib-ng ${ZLIB_NG_TAG} (--zlib-compat) compiled with
 -march=znver1 + AVX2/PCLMULQDQ + FullLTO + 2-Pass PGO for AMD Zen 1.
EOF

cp -a "${STAGE_SHARED}/usr/include/"*.h "${PKG_DEV}/usr/include/"
cp -a "${STAGE_STATIC}/usr/lib/x86_64-linux-gnu/libz.a" "${PKG_DEV}/usr/lib/x86_64-linux-gnu/"
ln -sf "libz.so.1" "${PKG_DEV}/usr/lib/x86_64-linux-gnu/libz.so"
if [[ -f "${STAGE_SHARED}/usr/lib/x86_64-linux-gnu/pkgconfig/zlib.pc" ]]; then
    cp -a "${STAGE_SHARED}/usr/lib/x86_64-linux-gnu/pkgconfig/zlib.pc" "${PKG_DEV}/usr/lib/x86_64-linux-gnu/pkgconfig/"
fi
cp -f "${SRC_DIR}/LICENSE.md" "${PKG_DEV}/usr/share/doc/zlib1g-dev/copyright"

INST_KB_DEV="$(du -sk "${PKG_DEV}/usr" | awk '{print $1}')"
cat > "${PKG_DEV}/DEBIAN/control" <<EOF
Package: zlib1g-dev
Source: zlib
Version: ${TARGET_VER}
Architecture: amd64
Multi-Arch: same
Maintainer: LMDE znver1 Project <https://github.com/GamingTux/lmde-znver1>
Installed-Size: ${INST_KB_DEV}
Depends: zlib1g (= ${TARGET_VER}), libc6-dev | libc-dev
Provides: libz-dev
Conflicts: zlib1-dev
Section: libdevel
Priority: optional
Homepage: https://github.com/zlib-ng/zlib-ng
Description: compression library - development (zlib-ng ${ZLIB_NG_TAG} znver1 compat)
 Development headers and non-LTO static library for LMDE 7 amd64 znver1 zlib-ng.
EOF

OUT_RT_DEB="${OUT_DIR}/zlib1g_${TARGET_VER}_amd64.deb"
OUT_DEV_DEB="${OUT_DIR}/zlib1g-dev_${TARGET_VER}_amd64.deb"
OUT_I386_DEB="${OUT_DIR}/zlib1g_${TARGET_VER}_i386.deb"
dpkg-deb -Zxz -z9 --root-owner-group -b "$PKG_RT" "$OUT_RT_DEB"
dpkg-deb -Zxz -z9 --root-owner-group -b "$PKG_DEV" "$OUT_DEV_DEB"

log "=== 7b. Building & packaging zlib1g:i386 (${TARGET_VER}) for Multi-Arch: same ==="
BI386_DIR="${WORK_DIR}/build_i386"
STAGE_I386="${WORK_DIR}/stage_i386"
PKG_I386="${WORK_DIR}/pkg_zlib1g_i386"
rm -rf "$BI386_DIR" "$STAGE_I386" "$PKG_I386"
cmake -S "$SRC_DIR" -B "$BI386_DIR" \
    -G Ninja \
    -DCMAKE_C_COMPILER="$CC_BIN" \
    -DCMAKE_INSTALL_PREFIX=/usr \
    -DCMAKE_INSTALL_LIBDIR=lib/i386-linux-gnu \
    -DZLIB_COMPAT=ON \
    -DZLIB_ENABLE_TESTS=OFF \
    -DWITH_GTEST=OFF \
    -DWITH_NATIVE_INSTRUCTIONS=OFF \
    -DWITH_OPTIM=ON \
    -DWITH_AVX2=ON \
    -DWITH_PCLMULQDQ=ON \
    -DWITH_SSE42=ON \
    -DWITH_SSSE3=ON \
    -DBUILD_SHARED_LIBS=ON \
    -DCMAKE_C_FLAGS="-m32 -O3 -march=znver1 -mtune=znver1" \
    -DCMAKE_SHARED_LINKER_FLAGS="-m32 -fuse-ld=lld -Wl,-O2 -Wl,-z,relro -Wl,-z,now"
cmake --build "$BI386_DIR" -j"$JOBS"
DESTDIR="$STAGE_I386" cmake --install "$BI386_DIR"

mkdir -p "${PKG_I386}/DEBIAN" "${PKG_I386}/usr/lib/i386-linux-gnu" "${PKG_I386}/usr/share/doc/zlib1g"
BUILT_I386_SO="$(find "${STAGE_I386}/usr/lib/i386-linux-gnu" -maxdepth 1 -type f -name 'libz.so.1.*' | head -n 1)"
test -f "$BUILT_I386_SO"
BUILT_I386_NAME="$(basename "$BUILT_I386_SO")"
cp -a "$BUILT_I386_SO" "${PKG_I386}/usr/lib/i386-linux-gnu/${BUILT_I386_NAME}"
strip --strip-unneeded "${PKG_I386}/usr/lib/i386-linux-gnu/${BUILT_I386_NAME}"
ln -sf "${BUILT_I386_NAME}" "${PKG_I386}/usr/lib/i386-linux-gnu/libz.so.1"
cp -f "${SRC_DIR}/LICENSE.md" "${PKG_I386}/usr/share/doc/zlib1g/copyright"

for meta in shlibs symbols triggers; do
    [[ -f "${STOCK_DIR}/ctrl_i386/${meta}" ]] && cp -f "${STOCK_DIR}/ctrl_i386/${meta}" "${PKG_I386}/DEBIAN/${meta}"
done

INST_KB_I386="$(du -sk "${PKG_I386}/usr" | awk '{print $1}')"
cat > "${PKG_I386}/DEBIAN/control" <<EOF
Package: zlib1g
Source: zlib
Version: ${TARGET_VER}
Architecture: i386
Multi-Arch: same
Maintainer: LMDE znver1 Project <https://github.com/GamingTux/lmde-znver1>
Installed-Size: ${INST_KB_I386}
Depends: libc6 (>= 2.4)
Breaks: libxml2 (<< 2.7.6.dfsg-2), texlive-binaries (<< 2009-12)
Conflicts: zlib1 (<= 1:1.0.4-7)
Section: libs
Priority: optional
Homepage: https://github.com/zlib-ng/zlib-ng
Description: compression library - runtime (zlib-ng ${ZLIB_NG_TAG} znver1 compat, i386)
 Drop-in ABI-compatible zlib-ng ${ZLIB_NG_TAG} (--zlib-compat, 32-bit Multi-Arch)
 compiled with -m32 -march=znver1 + AVX2/PCLMULQDQ for AMD Zen 1.
EOF

dpkg-deb -Zxz -z9 --root-owner-group -b "$PKG_I386" "$OUT_I386_DEB"

log "=== 8. Running ABI symbol parity & LD_PRELOAD smoke verification (amd64 + i386) ==="
python3 "${REPO_DIR}/scripts/verify-zlib-ng.py" "$OUT_RT_DEB" "$STOCK_ZLIB_DEB"
python3 "${REPO_DIR}/scripts/verify-zlib-ng.py" "$OUT_I386_DEB" "$STOCK_ZLIB_I386_DEB"

(cd "$OUT_DIR" && sha256sum "$(basename "$OUT_RT_DEB")" "$(basename "$OUT_DEV_DEB")" "$(basename "$OUT_I386_DEB")" > SHA256SUMS.txt)
printf '%s\n' "$TARGET_VER" > "${OUT_DIR}/pkg_ver.txt"
printf '%s\n' "$ZLIB_NG_TAG" > "${OUT_DIR}/zlib_ng_tag.txt"
ls -lh "$OUT_DIR"
log "SUCCESS: Built & verified zlib-ng ${ZLIB_NG_TAG} (${TARGET_VER})!"
