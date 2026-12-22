#!/bin/zsh
# Hidden window test runner. The product is built by mac/scripts/build.sh.
set -euo pipefail
umask 077
cd "${0:A:h:h:h}"
mac=$PWD
frame="${MORA_FRAME_ROOT:-${mac:h:h:h}/frame}"
source scripts/frame-resources.zsh
build="$mac/.build/FrameTests"
mkdir -p "$build"
stage=$(mktemp -d "$build/build-XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
app="$stage/FrameTests.app"
res="$app/Contents/Resources"
mkdir -p "$app/Contents"/{MacOS,PlugIns} "$res/p2p"
flags=(-DPLAYERQA -target arm64-apple-macosx15.0 -swift-version 5 -parse-as-library)
swiftc "${flags[@]}" -whole-module-optimization -O -module-name P2PCore -emit-module -emit-module-path "$stage/P2PCore.swiftmodule" -emit-object Sources/P2PCore/*.swift -o "$stage/core.o"
swiftc "${flags[@]}" -Onone -I "$stage" -module-name FrameTests -o "$app/Contents/MacOS/FrameTests" Sources/P2PDownloads/**/*.swift "$stage/core.o" Tests/FrameV2/{VerifyIntegrated,ReleaseFixtures}.swift
cp ../{cli,engine,file_actions,frame_archive,frame_archive_monitor,gui_bridge,http_download,install_amule,x_media,x_transfer,youtube_download,youtube_queue,youtube_session}.py "$res/p2p/"
stage_frame_resources "$mac" "${frame:A}" "$res" test
zsh FrameV2/samples.zsh "$res"
zsh FrameV2/player/build.zsh "$app/Contents/PlugIns/MoraPlayback.bundle" --qa
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.mora.frame.windowtests</string>
<key>CFBundleDisplayName</key><string>Mora Tests</string>
<key>CFBundleExecutable</key><string>FrameTests</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)</string>
<key>LSMinimumSystemVersion</key><string>$(plutil -extract LSMinimumSystemVersion raw Resources/Info.plist)</string>
</dict></plist>
PLIST
codesign --force -s - "$app"
codesign --verify --deep --strict "$app"
if [[ -e "$build/FrameTests.app" ]];then
  [[ ! -L "$build/FrameTests.app" && "$(plutil -extract CFBundleIdentifier raw "$build/FrameTests.app/Contents/Info.plist")" == dev.mora.frame.windowtests ]]
  mv "$build/FrameTests.app" "$stage/previous"
fi
mv "$app" "$build/"
echo "$build/FrameTests.app"
