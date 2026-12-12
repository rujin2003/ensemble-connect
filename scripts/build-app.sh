#!/bin/zsh
# Builds Ensemble.app into ./build and, with --install, copies it to ~/Applications.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
APP=build/Ensemble.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/Ensemble "$APP/Contents/MacOS/Ensemble"
cp Resources/Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "Built $APP"
if [[ "${1:-}" == "--install" ]]; then
  mkdir -p ~/Applications
  pkill -x Ensemble 2>/dev/null || true
  rm -rf ~/Applications/Ensemble.app
  cp -R "$APP" ~/Applications/
  echo "Installed ~/Applications/Ensemble.app"
fi
