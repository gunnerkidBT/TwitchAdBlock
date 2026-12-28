#!/bin/bash
# Build TwitchMods and patch it into a decrypted Twitch IPA in one go.
#
#   ./build.sh Twitch-decrypted.ipa               -> TwitchMods-<version>.ipa
#   ./build.sh Twitch-decrypted.ipa --no-plugins  -> no app extensions (fewer App IDs)
#   ./build.sh --debs                             -> rootful + rootless .debs in packages/
#
# Needs Theos (THEOS, default ~/theos) and Python 3. Run from anywhere.
set -euo pipefail

cd "$(dirname "$0")"
REPO="$PWD"
export THEOS="${THEOS:-$HOME/theos}"
VERSION="$(sed -n 's/^PACKAGE_VERSION = //p' Makefile)"

die() { echo "error: $*" >&2; exit 1; }
[ -f "$THEOS/makefiles/common.mk" ] || die "Theos not found at $THEOS. Install it: https://theos.dev/docs/installation"
command -v python3 >/dev/null || die "python3 not found"
[ -f fishhook/fishhook.c ] || git submodule update --init --recursive

if [ "${1:-}" = "--debs" ]; then
  # dpkg-deb refuses files with 777 permissions, which is how a Windows drive
  # looks from WSL, so build from a copy in the Linux home folder.
  WORK="$HOME/.twitchmods-deb-build"
  rm -rf "$WORK" && mkdir -p "$WORK"
  tar --exclude=.theos --exclude=packages --exclude=.git -cf - . | (cd "$WORK" && tar xf -)
  chmod -R u+rwX,go-w "$WORK"
  (cd "$WORK" && make clean >/dev/null &&
     make package FINALPACKAGE=1 &&
     make clean >/dev/null &&
     make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless)
  mkdir -p packages && cp "$WORK"/packages/*"$VERSION"*.deb packages/
  echo "Done: $(ls packages/*"$VERSION"*.deb | tr '\n' ' ')"
  exit 0
fi

IPA="${1:-}"
[ -n "$IPA" ] || die "usage: ./build.sh <decrypted Twitch .ipa> [--no-plugins]   or   ./build.sh --debs"
[ -f "$IPA" ] || die "$IPA not found"
IPA="$(cd "$(dirname "$IPA")" && pwd)/$(basename "$IPA")"
shift
NO_PLUGINS=""
[ "${1:-}" = "--no-plugins" ] && NO_PLUGINS="--no-plugins"

echo "== Building tweak $VERSION"
make SIDELOADED=1
DYLIB="$REPO/.theos/obj/debug/TwitchAdBlock.dylib"
[ -f "$DYLIB" ] || die "build finished but $DYLIB is missing"

APPEX_ARGS=()
if [ -z "$NO_PLUGINS" ]; then
  echo "== Building Safari extension"
  make -C SafariExtension
  APPEX_ARGS=(--appex "$REPO/SafariExtension/.theos/obj/debug/TwitchModsLinks.appex")
fi

OUT="$REPO/TwitchMods-$VERSION${NO_PLUGINS:+-no-plugins}.ipa"
echo "== Patching $(basename "$IPA")"
python3 tools/inject_ipa.py "$IPA" "$DYLIB" "$OUT" --mod-version "$VERSION" $NO_PLUGINS "${APPEX_ARGS[@]}"
echo "Done: $OUT"
