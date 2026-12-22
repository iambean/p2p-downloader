#!/bin/zsh
set -euo pipefail
project_root=${0:A:h:h}
source "$project_root/scripts/mora-packaging.zsh"
lock_mora_packaging "$project_root"
source_app="$project_root/dist/Mora.app"
target_app="/Applications/Mora.app"
legacy_app="/Applications/P2P Downloads.app"
if [[ ! -d "$source_app" ]]; then
  echo "请先运行 scripts/build.sh" >&2
  exit 1
fi
require_mora_bundle "$source_app"
codesign --verify --deep --strict "$source_app"
# Validate both names before replacing either; existing downloads are external.
for candidate in "$source_app" "$target_app" "$legacy_app"; do
  [[ -e "$candidate" || -L "$candidate" ]] || continue
  require_mora_bundle "$candidate"
  require_mora_closed "$candidate"
done

stage_dir=$(mktemp -d "${target_app:h}/.mora-install.XXXXXX")
staged_app="$stage_dir/pending.noindex/Mora.app"
previous_app="$stage_dir/previous.backup"
previous_legacy="$stage_dir/legacy.backup"
promoting=false
installed_ok=false
cleanup_install_stage() {
  if ! $installed_ok; then
    if $promoting && [[ ! -d "$staged_app" && -d "$target_app" ]]; then
      if ! mv "$target_app" "$staged_app"; then
        print -u2 -r -- "无法回退，旧应用保留在：$stage_dir"
        return 1
      fi
    fi
    if [[ -d "$previous_app" ]] && { [[ -e "$target_app" || -L "$target_app" ]] || ! mv "$previous_app" "$target_app"; }; then
      print -u2 -r -- "旧应用保留在：$stage_dir"
      return 1
    fi
    if [[ -d "$previous_legacy" ]] && { [[ -e "$legacy_app" || -L "$legacy_app" ]] || ! mv "$previous_legacy" "$legacy_app"; }; then
      print -u2 -r -- "旧应用保留在：$stage_dir"
      return 1
    fi
  fi
  rm -rf -- "$stage_dir"
}
trap cleanup_install_stage EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "${staged_app:h}"
ditto "$source_app" "$staged_app"
codesign --verify --deep --strict "$staged_app"
for candidate in "$source_app" "$target_app" "$legacy_app"; do
  [[ -e "$candidate" || -L "$candidate" ]] || continue
  require_mora_bundle "$candidate"
  require_mora_closed "$candidate"
  stop_frame_from_bundle "$candidate"
done
prepare_frame_library "$staged_app" "$HOME/Library/Application Support/Mora/Frame-v2"
if [[ -d "$target_app" ]]; then mv "$target_app" "$previous_app"; fi
if [[ -d "$legacy_app" ]]; then mv "$legacy_app" "$previous_legacy"; fi
promoting=true
mv "$staged_app" "$target_app"
codesign --verify --deep --strict "$target_app"
installed_ok=true
frame_helper="$target_app/Contents/Resources/bin/frame"
if [[ -x "$frame_helper" ]]; then
  frame_bin="$HOME/.local/bin/frame"
  mkdir -p "$HOME/.local/bin"
  replace_frame_link=false
  if [[ -e "$frame_bin" || -L "$frame_bin" ]]; then
    if [[ -L "$frame_bin" ]]; then
      resolved_frame_link=${frame_bin:A}
      case "$resolved_frame_link" in
        "$frame_helper"|"$source_app/Contents/Resources/bin/frame"|"$legacy_app/Contents/Resources/bin/frame"|"$HOME/code/frame/start-frame.command")
          replace_frame_link=true
          ;;
      esac
    fi
    if [[ "$replace_frame_link" == true ]]; then
      rm "$frame_bin"
    else
      echo "保留已有非 Mora frame 命令：$frame_bin" >&2
      frame_helper=""
    fi
  fi
  if [[ -n "$frame_helper" && ! -e "$frame_bin" && ! -L "$frame_bin" ]]; then
    ln -s "$frame_helper" "$frame_bin"
    echo "$frame_bin -> $frame_helper"
  fi
fi
rm -rf -- "$source_app"
echo "$target_app"
