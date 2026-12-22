#!/bin/zsh
set -euo pipefail

helper_dir=${0:A:h}
resource_root="$helper_dir/../p2p"
if [[ ! -d "$resource_root/frame" ]]; then
  print -u2 "Mora 集成版未包含 Frame 运行时：$resource_root/frame"
  exit 1
fi

typeset -a roots candidates
roots=(/opt/homebrew/bin /usr/local/bin "$HOME/.local/bin")
candidates=()
if [[ -n "${MORA_FRAME_PYTHON:-}" ]]; then
  candidates+=("$MORA_FRAME_PYTHON")
fi
for root in "${roots[@]}"; do
  candidates+=("$root/python3")
done
for root in "${roots[@]}"; do
  # Reverse numeric sort; do not consider python3.X-config or debug variants.
  candidates+=("$root"/python3.<10->(NnOn))
done
candidates+=(/usr/bin/python3)
python=""
for candidate in "${candidates[@]}"; do
  if [[ "$candidate" = /* && -x "$candidate" ]] &&
      "$candidate" -I -S -c 'import sys; sys.exit(sys.version_info < (3, 10))' </dev/null >/dev/null 2>&1; then
    python="$candidate"
    break
  fi
done
if [[ -z "$python" ]]; then
  print -u2 "未找到可运行的 Python 3.10 或更新版本。请安装后重试。"
  exit 1
fi

export PYTHONUTF8=1
export PYTHONDONTWRITEBYTECODE=1
export PYTHONPATH="$resource_root${PYTHONPATH:+:$PYTHONPATH}"
cd "$resource_root"
exec "$python" -m frame "$@"
