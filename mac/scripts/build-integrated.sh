#!/bin/zsh
# Compatibility entry point. The standard application now includes Frame V2.
set -eu
exec zsh "${0:A:h}/build.sh" "$@"
