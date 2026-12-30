#!/usr/bin/env bash
set -euo pipefail

if [[ "$EUID" -ne 0 ]]; then
    echo "Please run as root: sudo $0" >&2
    exit 1
fi

ARCH="$(uname -m)"
if [[ "$ARCH" != "x86_64" ]]; then
    echo "ERROR: This repository is for x86_64 (AMD Zen 1 / -march=znver1), not ${ARCH}." >&2
    exit 1
fi

if ! grep -qw avx2 /proc/cpuinfo || ! grep -qw sha_ni /proc/cpuinfo; then
    echo "WARNING: CPU flags avx2 + sha_ni (AMD Zen 1+) not both detected in /proc/cpuinfo!" >&2
    echo "Packages built with -march=znver1 may crash with SIGILL on unsupported CPUs." >&2
fi

REPO_URL="https://gamingtux.github.io/lmde-znver1"
KEYRING="/usr/share/keyrings/lmde-znver1.gpg"

echo "==> Installing LMDE znver1 GPG keyring"
curl -fsSL "${REPO_URL}/lmde-znver1.gpg" -o "$KEYRING"
chmod 644 "$KEYRING"

echo "==> Configuring APT source (/etc/apt/sources.list.d/lmde-znver1.list)"
cat > /etc/apt/sources.list.d/lmde-znver1.list <<EOF
deb [arch=amd64,i386 signed-by=${KEYRING}] ${REPO_URL} gigi main
EOF

echo "==> Configuring Equal-700 APT pinning (/etc/apt/preferences.d/lmde-znver1.pref)"
cat > /etc/apt/preferences.d/lmde-znver1.pref <<'EOF'
Package: *
Pin: origin "gamingtux.github.io"
Pin-Priority: 700

Package: firmware-linux firmware-linux-nonfree firmware-misc-nonfree firmware-amd-graphics firmware-atheros firmware-bnx2 firmware-bnx2x firmware-brcm80211 firmware-cavium firmware-cirrus firmware-intel-graphics firmware-intel-misc firmware-intel-sound firmware-ipw2x00 firmware-ivtv firmware-iwlwifi firmware-libertas firmware-marvell-prestera firmware-mediatek firmware-myricom firmware-netronome firmware-netxen firmware-qlogic firmware-realtek firmware-siano yt-dlp
Pin: release n=trixie-backports
Pin-Priority: 700
EOF

echo "==> Running apt-get update"
apt-get update

echo ""
echo "Done! Run 'sudo apt upgrade' to install the -march=znver1 optimized packages."
