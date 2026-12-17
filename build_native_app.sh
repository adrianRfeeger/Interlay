#!/bin/zsh
set -euo pipefail

cd "$(dirname "$0")"
ROOT="$PWD"

echo "Building Interlay for macOS..."

xcodebuild -project Nearo.xcodeproj -scheme Nearo -configuration Release \
  -derivedDataPath "$ROOT/build" -destination "platform=macOS" \
  CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO build -quiet

mkdir -p "$ROOT/dist"
rm -rf "$ROOT/dist/Interlay.app"
cp -r "$ROOT/build/Build/Products/Release/Interlay.app" "$ROOT/dist/Interlay.app"

# Fix framework symlinks if present
FRAMEWORK="$ROOT/dist/Interlay.app/Contents/Frameworks/MediaRemoteAdapter.framework"
if [[ -d "$FRAMEWORK" ]]; then
  cd "$FRAMEWORK"
  rm -rf MediaRemoteAdapter Resources Current Versions/Current
  ln -s A Versions/Current
  ln -s Versions/Current/MediaRemoteAdapter MediaRemoteAdapter
  ln -s Versions/Current/Resources Resources
  cd "$ROOT"
fi

# Ad-hoc code sign the bundle
source "$ROOT/scripts/sign-app.sh"
sign_nearo_app "$ROOT/dist/Interlay.app" "$ROOT" --sign -

echo "Build successful: $ROOT/dist/Interlay.app"
