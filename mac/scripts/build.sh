#!/bin/zsh
set -euo pipefail
project_root=${0:A:h:h}
cd "$project_root"
source "$project_root/scripts/mora-packaging.zsh"
source "$project_root/scripts/frame-resources.zsh"
frame_source=${MORA_FRAME_ROOT:-"${project_root:h:h:h}/frame"}
frame_source=${frame_source:A}
use_ci_runtime=0
if [[ ! -f "$frame_source/frame/v2/runtime.py" ]]; then
  if [[ "${GITHUB_ACTIONS:-}" == true && -z "${MORA_FRAME_ROOT:-}" ]]; then
    use_ci_runtime=1
  else
    print -u2 "Frame V2 runtime missing in $frame_source"
    exit 1
  fi
fi
lock_mora_packaging "$project_root"
output="${MORA_APP_OUTPUT:-$project_root/dist/Mora.app}"
output="${output:a}"
if [[ "${output:t}" != *.app ]]; then
  print -u2 -r -- "构建输出须为 .app 路径：$output"
  exit 1
fi
mkdir -p "${output:h}"
output="${output:h:A}/${output:t}"
[[ "$output" != /Applications/* && "$output" != /Volumes/* ]] || { print -u2 '请构建到本机暂存目录，安装使用 install.sh。';exit 1; }
if [[ -e "$output" || -L "$output" ]]; then
  require_mora_bundle "$output"
fi
swift build -c release --arch arm64 --disable-automatic-resolution
release_bin=$(swift build -c release --arch arm64 --disable-automatic-resolution --show-bin-path)
stage_dir=$(mktemp -d "${output:h}/.mora-build.XXXXXX")
app="$stage_dir/pending.noindex/Mora.app"
previous="$stage_dir/previous.backup"
cleanup_build_stage() {
  if [[ -d "$previous" && -d "$app" ]]; then
    if [[ -e "$output" || -L "$output" ]] || ! mv "$previous" "$output"; then
      print -u2 -r -- "上一份构建保留在：$previous"
      return 1
    fi
  fi
  rm -rf -- "$stage_dir"
}
trap cleanup_build_stage EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if (( use_ci_runtime )); then
  source "$project_root/scripts/ci-runtime.zsh"
  frame_source="$stage_dir/runtime"
  stage_ci_runtime "$frame_source"
  MORA_PLAYBACK_BUNDLE="$frame_source/MoraPlayback.bundle"
fi
signing_identity=${P2P_SIGNING_IDENTITY:--}
sign_flags=(--force --sign "$signing_identity")
if [[ "$signing_identity" != "-" ]]; then
  sign_flags+=(--options runtime --timestamp)
fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/p2p" "$app/Contents/Helpers" "$app/Contents/Frameworks"
cp "$release_bin/P2PDownloads" "$app/Contents/MacOS/P2PDownloads"
strip -S "$app/Contents/MacOS/P2PDownloads"
install_name_tool -add_rpath '@executable_path/../Frameworks' "$app/Contents/MacOS/P2PDownloads"
ditto "$release_bin/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
codesign "${sign_flags[@]}" --deep "$app/Contents/Frameworks/Sparkle.framework"
cp "$release_bin/P2PFileOps" "$app/Contents/Helpers/P2PFileOps"
strip -S "$app/Contents/Helpers/P2PFileOps"
codesign "${sign_flags[@]}" "$app/Contents/Helpers/P2PFileOps"
cp Resources/Info.plist "$app/Contents/Info.plist"
for module in engine.py cli.py gui_bridge.py file_actions.py http_download.py install_amule.py x_media.py x_transfer.py youtube_download.py youtube_queue.py youtube_session.py frame_archive.py frame_archive_monitor.py; do
  cp "$project_root/../$module" "$app/Contents/Resources/p2p/"
done
res="$app/Contents/Resources"
stage_frame_resources "$project_root" "$frame_source" "$res" app
ditto "$project_root/../locales" "$res/locales"
# Keep the standalone command usable for existing CLI installations. The app,
# downloader and sharing endpoints all use the V2 host above.
mkdir -p "$res/bin"
rsync -a --exclude='__pycache__' --exclude='v2/' --include='*/' --include='*.py' --include='web/*.html' --include='web/*.js' \
  --include='web/*.css' --include='prompts/*.md' --include='prompts/*.json' --exclude='*' \
  "$frame_source/frame/" "$res/p2p/frame/"
install -m 755 "$project_root/scripts/frame-launcher.zsh" "$res/bin/frame"
frame_python=${MORA_FRAME_PYTHON:-"$frame_source/.venv/bin/python"}
if (( use_ci_runtime )); then
  ditto "$frame_source/segno" "$res/p2p/segno"
  cp "$frame_source/segno-LICENSE.txt" "$res/"
elif [[ -x "$frame_python" ]]; then
  segno_path=$("$frame_python" -IB -c 'import pathlib,segno; print(pathlib.Path(segno.__file__).resolve().parent)' 2>/dev/null || true)
  if [[ -n "$segno_path" ]]; then
    rsync -a --exclude '__pycache__' --exclude '*.pyc' "$segno_path/" "$res/p2p/segno/"
    for license in "${segno_path:h}"/segno-*.dist-info/licenses/LICENSE*(N); do
      cp "$license" "$res/segno-LICENSE.txt"
    done
  fi
fi
iconset="$project_root/.build/AppIcon.iconset"
mkdir -p "$iconset"
xcrun swift scripts/MakeIcon.swift "$project_root/.build/AppIcon.png"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$project_root/.build/AppIcon.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" "$project_root/.build/AppIcon.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
playback_module="$app/Contents/PlugIns/MoraPlayback.bundle"
if [[ -n "${MORA_PLAYBACK_BUNDLE:-}" ]]; then
  ditto "$MORA_PLAYBACK_BUNDLE" "$playback_module"
else
  zsh "$project_root/FrameV2/player/build.zsh" "$playback_module"
fi
[[ "$(plutil -extract CFBundleIdentifier raw "$playback_module/Contents/Info.plist")" == com.xinfan.p2p-downloads.playback &&
   "$(plutil -extract MoraFrameProtocol raw "$playback_module/Contents/Info.plist")" == 2 &&
   -x "$playback_module/Contents/MacOS/MoraPlayback" ]] || { print -u2 "需要支持 Frame V2 的播放器。";exit 1; }
codesign "${sign_flags[@]}" "$playback_module"
cp "$project_root/../THIRD_PARTY_NOTICES.md" "$app/Contents/Resources/"
install -m 644 "$project_root/.build/checkouts/Sparkle/LICENSE" "$app/Contents/Resources/SPARKLE-LICENSE.txt"
chmod -R a+rX "$app"
codesign "${sign_flags[@]}" "$app"
codesign --verify --deep --strict "$app"
if [[ -e "$output" || -L "$output" ]]; then
  require_mora_bundle "$output"
  require_mora_closed "$output"
  stop_frame_from_bundle "$output"
  mv "$output" "$previous"
fi
mv "$app" "$output"
echo "$output"
