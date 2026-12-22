lock_mora_packaging() {
  local lock_file="$1/.build/mora-packaging.lock"
  mkdir -p "${lock_file:h}"
  : >> "$lock_file"
  zmodload zsh/system
  zsystem flock -f mora_packaging_lock "$lock_file"
}

require_mora_bundle() {
  local bundle="$1" identity
  if [[ -d "$bundle" && ! -L "$bundle" ]]; then
    identity=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$bundle/Contents/Info.plist" 2>/dev/null || true)
    [[ "$identity" == com.xinfan.p2p-downloads ]] && return 0
  fi
  print -u2 -r -- "目标路径上的应用不属于 Mora：$bundle"
  return 1
}

require_mora_closed() {
  local bundle="$1" processes executable
  processes=$(/bin/ps -axo comm=)
  for executable in ${(f)processes}; do
    if [[ "$executable" == "$bundle/Contents/MacOS/P2PDownloads" ]]; then
      print -u2 -r -- "请先退出 Mora 再替换应用：$bundle"
      return 1
    fi
  done
}

stop_frame_from_bundle() {
  local bundle="$1" socket_path pid workdir command_line interpreter
  socket_path=${FRAME_ARCHIVE_SOCKET:-${FRAME_ARCHIVE_STATE_DIR:-${FRAME_STATE_DIR:-$HOME/Library/Application Support/FRAME}}/v1/archive.sock}
  [[ -S "$socket_path" ]] || return 0
  for pid in ${(f)$(/usr/sbin/lsof -nP -t "$socket_path" 2>/dev/null || true)}; do
    workdir=$(/usr/sbin/lsof -a -p "$pid" -d cwd -Fn 2>/dev/null || true)
    [[ "${workdir##*$'\n'n}" == "$bundle"/* ]] || continue
    command_line=$(/bin/ps -p "$pid" -o command=)
    if [[ "$command_line" != *' -m frame.archive_service '* || "$command_line" != *"$socket_path"* ]]; then
      print -u2 -r -- "应用包仍在使用中：$bundle"
      return 1
    fi
    interpreter=$(/bin/ps -p "$pid" -o comm=)
    "$interpreter" - "$socket_path" "$pid" <<'PY'
import json
import os
import signal
import socket
import sys
import time

path, pid = sys.argv[1], int(sys.argv[2])

def status(method):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
        connection.settimeout(3)
        connection.connect(path)
        connection.sendall((json.dumps({"method": method, "params": {}}) + "\n").encode())
        with connection.makefile("rb") as response:
            return json.loads(response.readline())["result"]

try:
    if status("scan_status")["phase"] in {"enumerating", "hashing", "stopping", "stopped", "saving"}:
        sys.exit("请先完成 Frame 扫描或处理停止后的结果，再更新应用。")
    if status("web_status")["server_running"]:
        sys.exit("请先关闭 Frame 的片库网页和共享，再更新应用。")
    os.kill(pid, signal.SIGTERM)
    deadline = time.monotonic() + 10
    while os.path.exists(path) and time.monotonic() < deadline:
        time.sleep(0.1)
    if os.path.exists(path):
        sys.exit("Frame 后台尚未退出，请稍后再更新应用。")
except (OSError, ValueError, KeyError):
    sys.exit("无法确认 Frame 后台状态。当前应用已保留。")
PY
    return $?
  done
}

# Invoked only by the installer after the old writer has exited. Never inherit
# directory permissions or a working database from a preview installation.
prepare_frame_library() (
  set -euo pipefail
  umask 077
  local resources="$1/Contents/Resources" library="$2"
  local original="$HOME/Library/Application Support/FRAME/archive/index.json"
  [[ -f "$resources/MORA_FRAME_V2" && -f "$original" ]] || return 0
  if [[ -e "$library" || -L "$library" ]]; then
    [[ -d "$library" && ! -L "$library" && -s "$library/migration.json" &&
       -s "$library/engine.json" && -f "$library/v1/capture.json" ]] || {
      print -u2 "检测到已有片库，无法确认其迁移状态。保留已有应用和资料。"
      return 1
    }
    return 0
  fi
  local work
  work=$(mktemp -d /private/tmp/mora-upgrade-XXXXXXXX)
  trap 'rm -rf -- "$work"' EXIT
  zsh "$resources/tools/capture-local.zsh" "$work/metadata"
  mkdir -p -m 700 "${library:h}"
  MORA_ACTIVATED=1 /opt/homebrew/bin/python3 -IBS "$resources/tools/prepare_mora.py" "$work/metadata" --output "$library" --link-verified
)
