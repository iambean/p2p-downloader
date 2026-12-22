#!/bin/zsh
# Stage the model pack for this Mac only. Keep model weights out of the distribution and signed bundle.
set -eu
umask 077
cd "${0:A:h:h}"
folder="$HOME/.local/share/mora"
mkdir -p "$folder"
[[ "${folder:A}" == "$folder" && -O "$folder" && ! -e "$folder/models" && ! -L "$folder/models" ]]
stage=$(mktemp -d "$folder/.model-stage-XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
for dir in build-studio-support build-workbench-support; do
  [[ -d "$dir" && ! -L "$dir" ]]
  cp -cR "$dir" "$stage/"
done
[[ -s "$stage/build-studio-support/model/model.bin" && -s "$stage/build-workbench-support/model/model.safetensors" && -x "$stage/build-workbench-support/mlx/bin/python" ]]
mv -n "$stage" "$folder/models"
[[ ! -e "$stage" ]]
