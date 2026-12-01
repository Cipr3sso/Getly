#!/usr/bin/env bash
set -euo pipefail

echo "=== Getly iOS — Setup WSL2 (Swift + xtool) ==="

# 1. Dipendenze base Ubuntu
if command -v apt-get >/dev/null 2>&1; then
  sudo apt-get update -qq
  sudo apt-get install -y curl unzip tar xz-utils libfuse2 clang lld pkg-config
fi

# 2. Swift toolchain (swiftly / Swift 6)
if ! command -v swift >/dev/null 2>&1; then
  echo "[*] Installazione swiftly + Swift toolchain..."
  curl -fsSL https://download.swift.org/swiftly/linux/swiftly-install.sh | bash -s -- -y
  export PATH="$HOME/.local/share/swiftly/bin:$PATH"
  swiftly install latest
fi
swift --version

# 3. xtool AppImage
mkdir -p "$HOME/.local/bin"
XTOOL_BIN="$HOME/.local/bin/xtool"
if [ ! -x "$XTOOL_BIN" ]; then
  ARCH="$(uname -m)"
  echo "[*] Download xtool AppImage ($ARCH)..."
  curl -fsSL "https://github.com/xtool-org/xtool/releases/latest/download/xtool-${ARCH}.AppImage" -o "$XTOOL_BIN"
  chmod +x "$XTOOL_BIN"
fi
export PATH="$HOME/.local/bin:$PATH"
xtool --version

echo ""
echo "=== Prossimi passi ==="
echo "1. Scarica Xcode.xip dal portale Apple Developer (basta Apple ID gratuito)."
echo "2. Estrai l'SDK iOS con:"
echo "   xtool sdk install /mnt/c/Users/carlo/Downloads/Xcode_*.xip"
echo "3. Compila Getly.ipa non firmato (nessun Apple ID richiesto su xtool):"
echo "   cd /mnt/c/Users/carlo/Documents/antigravity/resilient-heisenberg/ios"
echo "   xtool dev build -c release --ipa"
echo "4. Firma e installa ios/xtool/Getly.ipa su iPhone con il tuo certificato (Feather, ESign, KSign, Sideloadly o zsign)."
