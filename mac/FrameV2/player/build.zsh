#!/bin/zsh
# Build against the existing checkout and the same locally cached libVLC.
# Never patch the user's ChaosPlayer checkout, DerivedData, or installed player.
set -euo pipefail
umask 077
cd "${0:A:h:h:h:h}"
out="${1:a}"
mode="${2:-}"
player="${MORA_CHAOS_ROOT:-${CHAOS_PLAYER_SOURCE:-$HOME/code/chaos-player}}"
if [[ -z "${CHAOS_DERIVED_DATA:-}" ]];then
  caches=("$HOME"/Library/Developer/Xcode/DerivedData/ChaosPlayer-*/Build/Products/Release/libvlc.a(Nom))
  (( ${#caches} )) || { echo "Missing local ChaosPlayer release dependencies" >&2; exit 1; }
  CHAOS_DERIVED_DATA="${caches[1]:h:h:h:h}"
fi
vlc="$CHAOS_DERIVED_DATA/SourcePackages/checkouts/SwiftVLC/Sources"
lib="$CHAOS_DERIVED_DATA/Build/Products/Release/libvlc.a"
core="$player/Packages/ChaosPlayerCore/Sources/ChaosPlayerCore"
src="$player/Apps/macOS/ChaosPlayer"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/frame-plugin.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
cp "$core"/Playback/{PlaybackEngine,ScrubPreview}.swift "$src/ChaosPlayerApp.swift" "$src/Views/MoraPlaybackView.swift" "$tmp/"
(cd "$tmp" && patch -t -F0 -p0) < mac/FrameV2/player/player.patch
common=(-parse-as-library -target arm64-apple-macosx15.0 -I "$tmp" -I "$vlc/CLibVLC/include" -whole-module-optimization -O)
identifier=com.xinfan.p2p-downloads.playback
case "$mode" in
  "") ;;
  --qa) common+=(-DPLAYERQA); identifier=dev.mora.frame.qa.playback ;;
  *) print -u2 "Unsupported playback build target"; exit 64 ;;
esac
swiftc "${common[@]}" -swift-version 6 -module-name SwiftVLC -enable-upcoming-feature NonisolatedNonsendingByDefault -enable-experimental-feature Lifetimes -emit-module -emit-module-path "$tmp/SwiftVLC.swiftmodule" -emit-object "$vlc"/SwiftVLC/**/*.swift mac/FrameV2/player/FrameByteSource.swift -o "$tmp/SwiftVLC.o"
files=()
for f in "$core"/**/*.swift;do
  [[ -f "$tmp/${f:t}" ]] && f="$tmp/${f:t}"
  files+=("$f")
done
swiftc "${common[@]}" -swift-version 6 -module-name ChaosPlayerCore -emit-module -emit-module-path "$tmp/ChaosPlayerCore.swiftmodule" -emit-object "${files[@]}" mac/Sources/P2PDownloads/FrameV2/SGateChannel.swift mac/FrameV2/player/FrameInput.swift -o "$tmp/ChaosPlayerCore.o"
swiftc "${common[@]}" -swift-version 5 -module-name MoraPlayback -DMORA_PLAYER -emit-object "$tmp/ChaosPlayerApp.swift" "$src/Views/PlayerComponents.swift" "$tmp/MoraPlaybackView.swift" mac/FrameV2/player/FrameQueueCover.swift -o "$tmp/MoraPlayback.o"
clang -target arm64-apple-macosx15.0 -I "$vlc/CLibVLC/include" -c "$vlc/CLibVLC/shim.c" -o "$tmp/CLibVLC.o"
frameworks=()
for libname in AudioToolbox AudioUnit AVFoundation AVKit CoreAudio CoreFoundation CoreGraphics CoreImage CoreMedia CoreServices CoreText CoreVideo Foundation IOKit IOSurface OpenGL QuartzCore Security SystemConfiguration VideoToolbox;do
  frameworks+=(-framework "$libname")
done
mkdir -p "$out/Contents/MacOS"
sed 's/$(EXECUTABLE_NAME)/MoraPlayback/g;s/$(PRODUCT_BUNDLE_IDENTIFIER)/'"$identifier"'/g' "$src/MoraPlayback-Info.plist" > "$out/Contents/Info.plist"
swiftc -target arm64-apple-macosx15.0 -Xlinker -bundle -o "$out/Contents/MacOS/MoraPlayback" "$tmp"/*.o "$lib" "${frameworks[@]}" -lbz2 -lc++ -liconv -lresolv -lsqlite3 -lxml2 -lz
plutil -insert MoraFrameProtocol -integer 2 "$out/Contents/Info.plist"
codesign --force --sign - "$out"
codesign --verify --strict "$out"
