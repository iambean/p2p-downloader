# Shared packaging for the main application and its native window tests.
# All paths are explicit. Neither mode reads the installed app or a live catalog.
stage_frame_resources() {
  local mac="$1" frame="$2" res="$3" mode="$4"
  [[ -f "$frame/frame/v2/runtime.py" && -f "$frame/frame/v2/attachments.py" &&
     -f "$frame/tools/prepare_mora.py" ]] || { print -u2 '缺少 Frame V2 源码，请设置 MORA_FRAME_ROOT。';return 1; }
  mkdir -p "$res"/{Library,FrameLibrary,frame/v2,p2p/frame,Artwork}
  cp "$mac"/Resources/v2/*.{js,css,html} "$res/Library/"
  cp "$mac"/Resources/FrameLibrary/*.{js,css,html} "$res/FrameLibrary/"
  cp "$mac"/Resources/Artwork/*.jpg "$res/Artwork/"
  cp "$frame"/frame/{__init__,identity,library_presentation,volumes}.py "$res/frame/"
  # The original single-drive pilot and its private mount rules are not
  # part of Mora. The production media adapter only uses the generic Reader.
  python3 -IBS "$mac/scripts/stage-frame-v2.py" "$frame/frame/v2" "$res/frame/v2"
  cp "$frame"/frame/{__init__,cloud_stream,cloud_stream_cache}.py "$res/p2p/frame/"
  cp "$mac"/FrameV2/resources/{host.py,fetch.py,frame_share.py,runtime_check.py,provider.sb,mlx.sb} "$res/"
  cp "$mac/FrameV2/resources/reader.py" "$res/readonly_host.py"
  cp "$mac/../frame_bridge.py" "$res/p2p/"
  ditto "$mac/../locales" "$res/p2p/locales"
  case "$mode" in
    app)
      touch "$res/MORA_FRAME_V2"
      mkdir -p "$res/tools"
      cp "$frame"/tools/{capture-local.zsh,capture_mora.py,prepare_mora.py,read-local-v1.sb} "$res/tools/"
      cp "$mac"/FrameV2/{runtime,readonly}.sb "$res/"
      ;;
    test)
      cp "$mac/Tests/FrameV2/catalog-test.sb" "$res/runtime.sb"
      cp "$mac/Tests/FrameV2/fetch-test.sb" "$res/"
      cp "$res/runtime.sb" "$res/readonly.sb"
      print '(deny file-write* (subpath (param "STATE")))' >> "$res/readonly.sb"
      ;;
    *) return 64 ;;
  esac
  sed '/^(deny network\*)/d' "$res/readonly.sb" > "$res/share.sb"
  print '(deny network-outbound)' >> "$res/share.sb"
}
