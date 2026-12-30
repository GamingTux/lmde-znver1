#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C.UTF-8
export LANG=C.UTF-8

REPO_ROOT="$(pwd)"
PKG_LIST="${PKG_LIST:-${REPO_ROOT}/packages.txt}"
HOST_DPKG_ARCH="$(dpkg --print-architecture 2>/dev/null || echo amd64)"
EXISTING_INDEX="${EXISTING_INDEX:-${REPO_ROOT}/repo/dists/gigi/main/binary-${HOST_DPKG_ARCH}/Packages}"
SHARD_INDEX="${SHARD_INDEX:-1}"
SHARD_TOTAL="${SHARD_TOTAL:-1}"
OUT_DIR="${SHARD_OUTPUT_DIR:-${REPO_ROOT}/repo/pool/main}"
ONLY_MULTIARCH_I386_LIBS="${ONLY_MULTIARCH_I386_LIBS:-0}"
ALLOW_BACKPORTS="${ALLOW_BACKPORTS:-0}"
SUFFIX="+c0zn1"
JOBS="${BUILD_JOBS:-$(nproc)}"

mkdir -p "$OUT_DIR"

log() {
    printf '[%s] [znver1] %s\n' "$(date -u +%H:%M:%S)" "$*"
}

# Pure architecture targeting for AMD Zen 1 (-march=znver1) — keeps each package's exact Debian upstream build flags
export DEB_CFLAGS_APPEND="-march=znver1 -mtune=znver1"
export DEB_CXXFLAGS_APPEND="-march=znver1 -mtune=znver1"
export RUSTFLAGS="-C target-cpu=znver1"
export DEB_BUILD_OPTIONS="nocheck noautodbgsym parallel=${JOBS}"
export DEBFULLNAME="LMDE znver1 Builder"
export DEBEMAIL="builder@lmde-znver1.local"

# Load packages.txt
mapfile -t ALL_PKGS < <(sed 's/#.*//' "$PKG_LIST" | awk 'NF {print $1}' | awk '!seen[$0]++')
log "Loaded ${#ALL_PKGS[@]} packages from ${PKG_LIST} (shard ${SHARD_INDEX}/${SHARD_TOTAL}, jobs=${JOBS})"

# Parse already-built source versions in existing gh-pages index
declare -A EXISTING_VERS=()
if [[ -f "$EXISTING_INDEX" ]]; then
    while IFS=$'\t' read -r s v; do
        [[ -n "$s" && -n "$v" ]] && EXISTING_VERS["${s}=${v}"]=1
    done < <(python3 - "$EXISTING_INDEX" <<'PY'
import sys
txt = open(sys.argv[1], encoding="utf-8", errors="ignore").read()
for stanza in txt.split("\n\n"):
    p = s = v = ""
    for line in stanza.splitlines():
        if line.startswith("Package: "): p = line[9:].strip()
        elif line.startswith("Source: "): s = line[8:].strip().split()[0]
        elif line.startswith("Version: "): v = line[9:].strip()
    if not s:
        s = p
    if v:
        print(f"{s}\t{v}")
        if p and p != s:
            print(f"{p}\t{v}")
PY
)
fi

resolve_upstream_ver() {
    local pkg="$1"
    python3 - "$pkg" "$ALLOW_BACKPORTS" <<'PY'
import subprocess, sys
pkg = sys.argv[1]
allow_bpo = sys.argv[2] == "1"
try:
    out = subprocess.check_output(["apt-cache", "showsrc", pkg], text=True, stderr=subprocess.DEVNULL, errors="ignore")
except subprocess.CalledProcessError:
    sys.exit(0)
best = ""
for stanza in out.split("\n\n"):
    sp = sv = ""
    for line in stanza.splitlines():
        if line.startswith("Package: "): sp = line[9:].strip()
        elif line.startswith("Version: "): sv = line[9:].strip()
    if sp != pkg or not sv or (not allow_bpo and "~bpo" in sv):
        continue
    if not best or subprocess.run(["dpkg", "--compare-versions", sv, "gt", best]).returncode == 0:
        best = sv
print(best)
PY
}

BUILT=()
SKIPPED=()
FAILED=()

for idx in "${!ALL_PKGS[@]}"; do
    if (( (idx % SHARD_TOTAL) + 1 != SHARD_INDEX )); then
        continue
    fi
    pkg="${ALL_PKGS[$idx]}"
    up_ver="$(resolve_upstream_ver "$pkg")"
    if [[ -z "$up_ver" ]]; then
        log "ERROR: Could not resolve upstream source version for ${pkg}"
        FAILED+=("${pkg}(no-src)")
        continue
    fi
    target_ver="${up_ver}${SUFFIX}"

    if [[ -n "${EXISTING_VERS["${pkg}=${target_ver}"]:-}" ]]; then
        log "SKIP: ${pkg} (${target_ver}) already in repo"
        SKIPPED+=("$pkg")
        continue
    fi

    log "=== Building ${pkg}: ${up_ver} -> ${target_ver} ==="
    BDIR="/tmp/build-${pkg}"
    rm -rf "$BDIR"
    mkdir -p "$BDIR"

    if (
        cd "$BDIR"
        apt-get source "${pkg}=${up_ver}"
        if [[ "$ALLOW_BACKPORTS" == "1" ]]; then
            apt-get build-dep -y -t trixie-backports "${pkg}=${up_ver}" || apt-get build-dep -y "${pkg}=${up_ver}"
        else
            apt-get build-dep -y "${pkg}=${up_ver}"
        fi
        SRC_SUBDIR="$(find "$BDIR" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
        [[ -d "$SRC_SUBDIR" ]]
        cd "$SRC_SUBDIR"
        ORIG_DATE="$(dpkg-parsechangelog -S Date)"
        export SOURCE_DATE_EPOCH="$(dpkg-parsechangelog -S Timestamp)"
        dch --newversion "$target_ver" --distribution gigi --force-distribution \
            "Rebuild optimized for AMD Zen 1 (-march=znver1)."
        sed -i "0,/^ -- .*$/s|^ -- .*$| -- ${DEBFULLNAME} <${DEBEMAIL}>  ${ORIG_DATE}|" debian/changelog
        dpkg-buildpackage -b -uc -us
    ); then
        shopt -s nullglob
        debs=()
        for f in "$BDIR"/*.deb; do
            bn="$(basename "$f")"
            case "$bn" in
                *-dbgsym_*.deb|*-dbg_*.deb|*-doc_*.deb|*-dev_*.deb|*-examples_*.deb|*-source_*.deb) continue ;;
            esac
            if [[ "$ONLY_MULTIARCH_I386_LIBS" == "1" ]]; then
                [[ "$bn" == *_i386.deb ]] || continue
                [[ "$(dpkg-deb -f "$f" Multi-Arch 2>/dev/null || true)" == "same" ]] || continue
            fi
            debs+=("$f")
        done
        shopt -u nullglob
        if [[ "${#debs[@]}" -gt 0 ]]; then
            cp -f "${debs[@]}" "$OUT_DIR/"
            log "OK: ${pkg} -> ${#debs[@]} .deb(s) copied"
            BUILT+=("$pkg")
        else
            log "ERROR: ${pkg} produced 0 .deb files"
            FAILED+=("${pkg}(no-deb)")
        fi
    else
        log "FAILED: ${pkg} (${target_ver})"
        FAILED+=("$pkg")
    fi

    rm -rf "$BDIR"
    apt-get clean || true
done

log "=== Shard ${SHARD_INDEX}/${SHARD_TOTAL} Summary ==="
log "Built:   ${#BUILT[@]} (${BUILT[*]:-none})"
log "Skipped: ${#SKIPPED[@]}"
log "Failed:  ${#FAILED[@]} (${FAILED[*]:-none})"

if [[ "${#FAILED[@]}" -gt 0 ]]; then
    printf '%s\n' "${FAILED[@]}" > "${OUT_DIR}/.failed_pkgs_${SHARD_INDEX}"
    touch "${REPO_ROOT}/.build_failed"
fi
