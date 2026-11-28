#!/bin/sh
set -eu

checks=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
profile=$(mktemp -d)
trap 'rm -rf -- "$profile"' EXIT
export HOME="$profile" XDG_CONFIG_HOME="$profile/config" XDG_DATA_HOME="$profile/data"
export XDG_CACHE_HOME="$profile/cache" GDK_BACKEND=x11 LANG=C.UTF-8

diff-inbox --help
test -f /usr/share/applications/diff-inbox.desktop
if command -v gh >/dev/null 2>&1; then
    echo 'The demo test requires a runtime with no GitHub CLI.' >&2
    exit 1
fi

if ! RUBYOPT="-r$checks/smoke_demo.rb" xvfb-run --auto-servernum \
    --error-file="$profile/xvfb.log" --server-args='-screen 0 1280x800x24' \
    timeout --kill-after=5s 45s diff-inbox --demo; then
    if [ -f "$profile/xvfb.log" ]; then cat "$profile/xvfb.log" >&2; fi
    exit 1
fi
test -s "$XDG_CACHE_HOME/pr-mgr-ruby/demo.sqlite3"
