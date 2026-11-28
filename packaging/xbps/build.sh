#!/bin/sh
set -eu

if [ "$#" -ne 1 ]; then
    echo "Usage: $0 OUTPUT_DIRECTORY" >&2
    exit 2
fi

recipe=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
source=$(CDPATH='' cd -- "$recipe/../.." && pwd)
mkdir -p -- "$1"
output=$(CDPATH='' cd -- "$1" && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

package=diff-inbox-0.1.0_1
arch=$(xbps-uhelper arch)
ruby_abi=$(ruby -e 'print RUBY_VERSION.split(".").first(2).join(".")')
next_ruby_abi=$(ruby -e 'major, minor = RUBY_VERSION.split("."); print "#{major}.#{minor.to_i + 1}"')
stage=$work/stage
app=$stage/usr/share/diff-inbox

install -d "$app/bin" "$stage/usr/bin" "$stage/usr/share/applications" \
    "$stage/usr/share/licenses/diff-inbox"
install -m 644 "$source/Gemfile" "$source/Gemfile.lock" "$app/"
install -m 755 "$source/bin/diff-inbox" "$app/bin/"
cp -R "$source/assets" "$source/lib" "$app/"
install -m 644 "$source/LICENSE" "$stage/usr/share/licenses/diff-inbox/LICENSE"
install -m 755 "$recipe/launcher" "$stage/usr/bin/diff-inbox"
install -m 644 "$recipe/diff-inbox.desktop" "$stage/usr/share/applications/"

(
    cd "$app"
    export BUNDLE_GEMFILE="$app/Gemfile" BUNDLE_PATH="$app/vendor/bundle"
    export BUNDLE_IGNORE_CONFIG=1 BUNDLE_FROZEN=true
    export BUNDLE_WITHOUT=development:test BUNDLE_DISABLE_SHARED_GEMS=true
    export BUNDLE_VERSION=system
    ruby -S bundle install
    ruby -S bundle check
)

# Keep installed gems and native extensions, without the download cache or build logs.
bundle_tree=$app/vendor/bundle/ruby
rm -rf -- "$bundle_tree"/*/cache
find "$bundle_tree" -type d -name .git -prune -exec rm -rf -- {} +
find "$bundle_tree" -type f \( -name gem_make.out -o -name mkmf.log \) -delete

cd "$output"
xbps-create -A "$arch" -n "$package" \
    -s 'Native Linux pull request inbox for maintainers' \
    -H 'https://github.com/Belligerently/diff-inbox' -l GPL-3.0-only \
    -D "ruby>=${ruby_abi}<${next_ruby_abi} gtk+3>=3.24_1 libgirepository>=1.0_1 libffi>=3.0_1 ca-certificates>=0" \
    "$stage"
xbps-rindex -af "$package.$arch.xbps"
