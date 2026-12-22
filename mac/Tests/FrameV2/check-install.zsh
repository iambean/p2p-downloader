#!/bin/zsh
# Only exercise the migration function. Never invoke the installer or modify /Applications.
set -euo pipefail
umask 077
cd "${0:A:h:h:h}"
source scripts/mora-packaging.zsh
app=${1:A}
copy=${2:A}
[[ "$app" == /private/tmp/*/Mora.app && "$copy" == /private/tmp/* &&
   -s "$copy/capture.json" && -f "$app/Contents/Resources/MORA_FRAME_V2" ]]
require_mora_bundle "$app"
codesign --verify --strict --deep "$app"
test_home=$(mktemp -d /private/tmp/mora-home-XXXXXXXX)
library=$(mktemp -d /private/tmp/frame-studio-test-XXXXXXXX)
trap 'rm -rf -- "$test_home" "$library"' EXIT
rmdir "$library"
export HOME="$test_home"
original="$HOME/Library/Application Support/FRAME"
prepare_frame_library "$app" "$library"
[[ ! -e "$library" ]]
print 'PASS empty installation keeps a fresh library'
mkdir -p "${original:h}"
ditto "$copy" "$original"
prepare_frame_library "$app" "$library"
cmp "$original/archive/index.json" "$copy/archive/index.json"
cmp "$library/v1/archive/index.json" "$copy/archive/index.json"
print 'PASS first install prepares V2 only from a read-only snapshot'
/opt/homebrew/bin/python3 -IBS - "$library/migration.json" <<'PY'
import sys,json
with open(sys.argv[1]) as f:
    receipt=json.load(f)
src,res=receipt['source'],receipt['result']
assert receipt['mode']=='confirmed' and res['allOldKeysMapped']
assert res['locations']==src['positions'] and res['items']==src['records']-src['pairs']
print('PASS verified pairs share one card and keep every original location')
PY
cp "$library/migration.json" "$test_home/receipt"
prepare_frame_library "$app" "$library"
cmp "$test_home/receipt" "$library/migration.json"
print 'PASS repeat install leaves V2 in place'
mv "$library/migration.json" "$library/partial"
if prepare_frame_library "$app" "$library";then exit 1;fi
[[ -f "$library/partial" && ! -e "$library/migration.json" ]]
print 'PASS incomplete profile blocks promotion without replacement'
