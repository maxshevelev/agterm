#!/usr/bin/env bash
# Fork-only: build the Intel (x86_64) DMG of agterm <version> for maxshevelev/agterm.
#
# Usage: scripts/fork-dmg.sh <x.y.z> [suffix]   # writes build/agterm-<x.y.z>[-suffix]-x86_64.dmg
#
# Not scripts/release.sh: that one notarizes, builds the Linux server in Docker and publishes umputun's release.
# Here the app carries the checksums of umputun's official agterm-server tarballs, which `agtermctl server install`
# downloads.
#
# Updates: the app's Sparkle feed is the fork's latest GitHub release, whose `appcast.xml` this script writes to
# build/appcast.xml; upload it with the DMG. The DMG is EdDSA-signed with the login keychain's `agterm-fork` key,
# whose public half is SUPublicEDKey in agterm/Info.plist. AGTERM_FORK_TAG names the release (default
# v<x.y.z>-intel.1) and AGTERM_FORK_NOTES a Markdown file the update dialog shows.
#
# Signing: AGTERM_FORK_SIGN_IDENTITY (a name or SHA-1 from `security find-identity -v -p codesigning`), else the
# keychain's "Developer ID Application" identity, else the self-signed "agterm fork signing", else ad-hoc.
# Developer ID signs with the hardened runtime and a timestamp, then notarizes and staples the app and the DMG
# with the login named by AGTERM_FORK_NOTARY_PROFILE and, optionally, AGTERM_FORK_NOTARY_KEYCHAIN. Neither has a
# default here: set them in ~/.config/agterm-fork/release.env, which this script sources and which stays local.
# A self-signed build has no hardened runtime: its library validation needs an Apple team id.
# Any certificate gives a designated requirement of identifier + certificate, the same for every build, so macOS
# privacy grants (Desktop, Downloads, …) survive an update and panes still running under the previous session
# host keep them. An ad-hoc requirement is the binary's cdhash, which every build changes.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
BUILD_DIR="$ROOT/build"
LOCAL_ENV="$HOME/.config/agterm-fork/release.env"
# shellcheck disable=SC1090
[ ! -f "$LOCAL_ENV" ] || . "$LOCAL_ENV"

VERSION="${1:-}"
SUFFIX="${2:+-$2}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "usage: scripts/fork-dmg.sh <x.y.z> [suffix]" >&2; exit 1; }
APP="$BUILD_DIR/DerivedData/Build/Products/Release/agterm.app"
DMG="$BUILD_DIR/agterm-$VERSION$SUFFIX-x86_64.dmg"

REPO="maxshevelev/agterm"
TAG="${AGTERM_FORK_TAG:-v$VERSION-intel.1}"
# Sparkle offers only a higher build number, so intel.2 and later of one upstream version append theirs
BUILD_NUMBER="$VERSION"
if [[ "$TAG" =~ -intel\.([0-9]+)$ ]] && [ "${BASH_REMATCH[1]}" -gt 1 ]; then BUILD_NUMBER="$VERSION.${BASH_REMATCH[1]}"; fi
NOTES="${AGTERM_FORK_NOTES:-}"
UPDATE_FEED="https://github.com/$REPO/releases/latest/download/appcast.xml"
APPCAST="$BUILD_DIR/appcast.xml"
SPARKLE_BIN="$BUILD_DIR/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin"
[ -z "$NOTES" ] || [ -f "$NOTES" ] || { echo "AGTERM_FORK_NOTES: no such file: $NOTES" >&2; exit 1; }

SIGN_ID="${AGTERM_FORK_SIGN_IDENTITY:-}"
if [ -z "$SIGN_ID" ]; then
  SIGN_ID="$(security find-identity -v -p codesigning | awk -F'"' '/"Developer ID Application:/ {print $2; exit}')"
fi
if [ -z "$SIGN_ID" ]; then
  SIGN_ID="$(security find-identity -v -p codesigning | awk '/"agterm fork signing"/ {print $2; exit}')"
fi
NOTARY_AUTH=()
DEVELOPER_ID=0
SIGN_FLAGS=()
if [ -n "$SIGN_ID" ]; then
  echo "==> signing identity: $SIGN_ID"
  if security find-identity -v -p codesigning | grep -F "$SIGN_ID" | grep -q '"Developer ID Application:'; then
    DEVELOPER_ID=1
    SIGN_FLAGS=(--options runtime --timestamp)
    # fail before the build, not after it
    [ -n "${AGTERM_FORK_NOTARY_PROFILE:-}" ] ||
      { echo "AGTERM_FORK_NOTARY_PROFILE is not set; put it in $LOCAL_ENV" >&2; exit 1; }
    NOTARY_AUTH=(--keychain-profile "$AGTERM_FORK_NOTARY_PROFILE")
    [ -z "${AGTERM_FORK_NOTARY_KEYCHAIN:-}" ] || NOTARY_AUTH+=(--keychain "$AGTERM_FORK_NOTARY_KEYCHAIN")
    xcrun notarytool history "${NOTARY_AUTH[@]}" >/dev/null ||
      { echo "notarytool cannot use the login from $LOCAL_ENV; unlock the screen and retry before saving it again" >&2; exit 1; }
  fi
else
  echo "==> WARNING: no signing identity, building AD-HOC: privacy grants will not survive updates"
fi

notarize() {
  local path="$1" json status id
  echo "==> notarizing $(basename "$path")"
  json="$(xcrun notarytool submit "$path" "${NOTARY_AUTH[@]}" --wait --output-format json)"
  status="$(printf '%s' "$json" | jq -r '.status')"
  id="$(printf '%s' "$json" | jq -r '.id')"
  if [ "$status" != "Accepted" ]; then
    echo "notarization failed: status=$status" >&2
    xcrun notarytool log "$id" "${NOTARY_AUTH[@]}" || true
    exit 1
  fi
}

# ── build ────────────────────────────────────────────────────────────────────
"$ROOT/scripts/setup.sh"
xcodegen generate >/dev/null
GIT_COMMIT="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
xcodebuild -project agterm.xcodeproj -scheme agterm -configuration Release \
  -derivedDataPath "$BUILD_DIR/DerivedData" \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" GIT_COMMIT="$GIT_COMMIT" \
  AGTERM_UPDATE_FEED="$UPDATE_FEED" ARCHS=x86_64 build
[ -d "$APP" ] || { echo "expected app not found: $APP" >&2; exit 1; }
FEED="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$APP/Contents/Info.plist" 2>/dev/null || true)"
[ "$FEED" = "$UPDATE_FEED" ] || { echo "SUFeedURL is '$FEED', expected the fork's $UPDATE_FEED" >&2; exit 1; }

# ── checksums of umputun's agterm-server tarballs ────────────────────────────
SERVER_DIR="$(mktemp -d)"
trap 'rm -rf "$SERVER_DIR"' EXIT
gh release download "v$VERSION" --repo umputun/agterm --dir "$SERVER_DIR" \
  --pattern "agterm-server-$VERSION-linux-aarch64.tar.gz" --pattern "agterm-server-$VERSION-linux-x86_64.tar.gz"
(cd "$SERVER_DIR" && shasum -a 256 "agterm-server-$VERSION-linux-aarch64.tar.gz" \
  "agterm-server-$VERSION-linux-x86_64.tar.gz") >"$APP/Contents/Resources/agterm-server.sha256"

# ── sign ─────────────────────────────────────────────────────────────────────
# Inside-out, as release.sh does: helpers without entitlements, never --deep on the app, which would stamp its
# TCC entitlements onto standalone executables.
if [ -n "$SIGN_ID" ]; then
  for helper in agtermctl zmx agterm-session-host; do
    codesign --force ${SIGN_FLAGS[@]+"${SIGN_FLAGS[@]}"} --sign "$SIGN_ID" "$APP/Contents/MacOS/$helper"
  done
  sparkle="$APP/Contents/Frameworks/Sparkle.framework"
  for nested in "$sparkle/Versions/B/XPCServices/Installer.xpc" "$sparkle/Versions/B/XPCServices/Downloader.xpc" \
    "$sparkle/Versions/B/Autoupdate" "$sparkle/Versions/B/Updater.app" "$sparkle"; do
    codesign --force ${SIGN_FLAGS[@]+"${SIGN_FLAGS[@]}"} --sign "$SIGN_ID" "$nested"
  done
  codesign --force ${SIGN_FLAGS[@]+"${SIGN_FLAGS[@]}"} --entitlements "$ROOT/agterm/agterm.entitlements" \
    --sign "$SIGN_ID" "$APP"
else
  codesign --force --entitlements "$ROOT/agterm/agterm.entitlements" --sign - "$APP"
fi
codesign --verify --deep --strict "$APP"
if [ -n "$SIGN_ID" ]; then
  for bin in "$APP" "$APP/Contents/MacOS/agterm-session-host" "$APP/Contents/MacOS/zmx"; do
    if codesign -dr - "$bin" 2>&1 | grep -q 'designated => cdhash'; then
      echo "$bin still has a cdhash requirement" >&2; exit 1
    fi
  done
fi
if [ "$DEVELOPER_ID" = "1" ]; then
  if codesign -d --entitlements - "$APP" 2>/dev/null | grep -q 'com.apple.security.cs.'; then
    echo "the Developer ID app carries a hardened-runtime exception" >&2; exit 1
  fi
  ZIP="$BUILD_DIR/agterm-$VERSION-notarize.zip"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
  notarize "$ZIP"
  rm -f "$ZIP"
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
  spctl -a -vv --type execute "$APP"
fi

# ── DMG ──────────────────────────────────────────────────────────────────────
STAGING="$BUILD_DIR/dmg-staging"
rm -rf "$STAGING"; mkdir -p "$STAGING"
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"
rm -f "$DMG"
hdiutil create -volname agterm -srcfolder "$STAGING" -ov -format UDZO "$DMG"
rm -rf "$STAGING"
# spctl rejects hdiutil's unsigned image, so the container is signed before notarization
if [ "$DEVELOPER_ID" = "1" ]; then
  codesign --force --timestamp --sign "$SIGN_ID" "$DMG"
  notarize "$DMG"
  xcrun stapler staple "$DMG"
  xcrun stapler validate "$DMG"
  spctl -a -vv -t open --context context:primary-signature "$DMG"
fi

# ── Sparkle appcast ──────────────────────────────────────────────────────────
# the signature covers the final DMG bytes
SPARKLE_SIG="$("$SPARKLE_BIN/sign_update" --account agterm-fork "$DMG")" || { echo "sign_update failed" >&2; exit 1; }
ED_SIG="$(sed -nE 's/.*sparkle:edSignature="([^"]+)".*/\1/p' <<<"$SPARKLE_SIG")"
"$SPARKLE_BIN/sign_update" --account agterm-fork --verify "$DMG" "$ED_SIG"
NOTES_MD="$([ -z "$NOTES" ] || cat "$NOTES")"
case "$NOTES_MD" in *']]>'*) echo "the notes contain ]]>, which would end the appcast CDATA" >&2; exit 1 ;; esac
MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' "$APP/Contents/Info.plist")"
[[ "$MIN_OS" =~ ^[0-9]+\.[0-9]+$ ]] && MIN_OS="$MIN_OS.0"
cat >"$APPCAST" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>agterm (Intel fork)</title>
    <item>
      <title>Version ${TAG#v}</title>
      <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
      <sparkle:version>$BUILD_NUMBER</sparkle:version>
      <sparkle:shortVersionString>${TAG#v}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MIN_OS</sparkle:minimumSystemVersion>
      <description sparkle:format="markdown"><![CDATA[$NOTES_MD]]></description>
      <enclosure url="https://github.com/$REPO/releases/download/$TAG/$(basename "$DMG")" $SPARKLE_SIG type="application/octet-stream"/>
    </item>
  </channel>
</rss>
EOF
xmllint --noout "$APPCAST"
echo "==> $DMG"
echo "==> $APPCAST for release $TAG"
shasum -a 256 "$DMG"
