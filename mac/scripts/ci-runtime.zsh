# Hosted runners have neither the Frame checkout nor the native player SDK.
# Import only the private dependencies from an immutable, reviewed Mora package.
# The app, helpers, all frontend resources and downloader are rebuilt from source.
stage_ci_runtime() {
  local dest="$1" version=0.6.6
  local expected=e8e97b68494f0ea1db2f143f5cbeca0ab2f55f2abb884a928f7605fe34ed733c
  local archive="${2:-$dest/runtime.zip}"
  mkdir -p "$dest"
  if [[ -z "${2:-}" ]]; then
    curl --fail --silent --show-error --location --proto '=https' --retry 8 --retry-all-errors \
      --retry-delay 10 --max-time 90 -o "$archive" \
      "https://github.com/iambean/p2p-downloader/releases/download/v$version/Mora-$version-arm64.zip"
  fi
  [[ "$(shasum -a 256 < "$archive" | cut -d' ' -f1)" == "$expected" ]] || {
    print -u2 'Unexpected Mora runtime archive digest'
    return 1
  }
  ditto -x -k "$archive" "$dest"
  local contents="$dest/Mora.app/Contents"
  local resources="$contents/Resources"
  codesign --verify --deep --strict "$dest/Mora.app"
  ditto "$resources/p2p/frame" "$dest/frame"
  ditto "$resources/frame" "$dest/frame"
  ditto "$resources/tools" "$dest/tools"
  ditto "$resources/p2p/segno" "$dest/segno"
  cp "$resources/segno-LICENSE.txt" "$dest/"
  ditto "$contents/PlugIns/MoraPlayback.bundle" "$dest/MoraPlayback.bundle"
}
