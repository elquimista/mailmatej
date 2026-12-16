#!/bin/bash
# Builds the app into ./build without Xcode.
#   scripts/bundle.sh            # release → build/MailMateJ.app
#   scripts/bundle.sh debug      # debug   → build/MailMateJ Dev.app (own bundle id, data folder and icon)
#   MMJ_VERSION=1.2.0 scripts/bundle.sh   # stamps that version (the release workflow passes the tag;
#                                         # without it, the latest v-tag's)
# Signing: uses the "MailMateJ Signing" certificate if it is in your keychain (see README), so
# keychain "Always Allow" survives rebuilds; otherwise ad-hoc. MMJ_SIGN_IDENTITY overrides the name.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
if [ "$CONFIG" = "debug" ]; then
  NAME="MailMateJ Dev"; BUNDLE_ID="app.mailmatej.MailMateJ.dev"; ICON="AppIcon-Dev"
  DEFAULT_ARCH="native"
else
  NAME="MailMateJ"; BUNDLE_ID="app.mailmatej.MailMateJ"; ICON="AppIcon"
  DEFAULT_ARCH="universal"
fi

ARCH="${MMJ_ARCH:-$DEFAULT_ARCH}"
ARCH_FLAGS=()
case "$ARCH" in
  universal) ARCH_FLAGS=(--arch arm64 --arch x86_64) ;;
  arm64|x86_64) ARCH_FLAGS=(--arch "$ARCH") ;;
  native|"") ;;
  *) echo "error: unknown MMJ_ARCH '$ARCH' (expected universal, arm64, x86_64, or native)" >&2; exit 1 ;;
esac

swift build -c "$CONFIG" ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --product MailMateJ
BIN="$(swift build -c "$CONFIG" ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)"

APP="${MMJ_OUT:-build/$NAME.app}"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/MailMateJ" "$APP/Contents/MacOS/MailMateJ"
if [ "$CONFIG" = "release" ]; then
  # Drops the debug map (the paths of the object files in .build; the debug info itself stays there),
  # 2.4 MB of it; function names stay, so crash reports still name them. strip keeps the linker's
  # signature valid (the app is signed below); removing that signature first left some builds in a
  # layout strip refuses ("link edit information does not fill the __LINKEDIT segment").
  strip -S "$APP/Contents/MacOS/MailMateJ"
fi
cp Resources/Info.plist "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy \
  -c "Set :CFBundleName $NAME" -c "Set :CFBundleDisplayName $NAME" -c "Set :CFBundleIdentifier $BUNDLE_ID" \
  "$APP/Contents/Info.plist"
# MMJ_VERSION (e.g. from a release tag, "1.2.0") stamps the version, else the latest v-tag does; the
# build number counts commits, so builds after a tag still tell apart.
VERSION="${MMJ_VERSION:-$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null | sed 's/^v//' || true)}"
if [ -n "$VERSION" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
fi
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(git rev-list --count HEAD 2>/dev/null || echo 1)" "$APP/Contents/Info.plist"
# The commit it's built from, shown in About ("+": with changes not yet committed).
COMMIT="$(git rev-parse --short HEAD 2>/dev/null || true)"
if [ -n "$COMMIT" ]; then
  git diff --quiet HEAD -- 2>/dev/null || COMMIT="$COMMIT+"
  /usr/libexec/PlistBuddy -c "Add :MMJCommit string $COMMIT" "$APP/Contents/Info.plist"
fi
# Where Check for Update looks: the public GitHub repository ("owner/name") the release workflow publishes
# releases to (this one is private): MMJ_UPDATE_REPOSITORY, else this one's name with "-releases" (from
# GITHUB_REPOSITORY in the workflow, else this checkout's origin).
SOURCE="${GITHUB_REPOSITORY:-$(git remote get-url origin 2>/dev/null | sed -E 's#\.git$##; s#.*[:/]([^/:]+/[^/:]+)$#\1#' || true)}"
REPOSITORY="${MMJ_UPDATE_REPOSITORY:-${SOURCE:+$SOURCE-releases}}"
if [ -n "$REPOSITORY" ]; then
  /usr/libexec/PlistBuddy -c "Add :MMJUpdateRepository string $REPOSITORY" "$APP/Contents/Info.plist"
fi
# Extracts a string field from a JSON file without capturing plutil's stdout error text on missing keys.
json_field() {
  local file="$1" key="$2" out
  if out="$(plutil -extract "$key" raw -o - "$file" 2>/dev/null)"; then
    printf '%s' "$out"
  fi
}

# The Google OAuth client for Gmail accounts: the JSON file Google Cloud downloads for a "Desktop app"
# client, at google-oauth-client.json (not in git) or MMJ_GOOGLE_OAUTH_JSON. Without it, adding a Gmail
# account says so.
GOOGLE_JSON="${MMJ_GOOGLE_OAUTH_JSON:-google-oauth-client.json}"
if [ -f "$GOOGLE_JSON" ]; then
  GOOGLE_ID="$(json_field "$GOOGLE_JSON" installed.client_id)"
  GOOGLE_SECRET="$(json_field "$GOOGLE_JSON" installed.client_secret)"
  if [ -n "$GOOGLE_ID" ]; then
    /usr/libexec/PlistBuddy -c "Add :MMJGoogleClientID string $GOOGLE_ID" \
      -c "Add :MMJGoogleClientSecret string $GOOGLE_SECRET" "$APP/Contents/Info.plist"
  else
    echo "warning: $GOOGLE_JSON has no installed.client_id (is it a Desktop app client?)" >&2
  fi
fi
# The Yahoo OAuth client for Yahoo & AOL Mail (Public Client with PKCE, redirect URI mailmatej://oauth/yahoo):
# yahoo-oauth-client.json (not in git) or MMJ_YAHOO_OAUTH_JSON: {"client_id": "...", "redirect_uri": "..."}.
YAHOO_JSON="${MMJ_YAHOO_OAUTH_JSON:-yahoo-oauth-client.json}"
if [ -f "$YAHOO_JSON" ]; then
  YAHOO_ID="$(json_field "$YAHOO_JSON" client_id)"
  [ -n "$YAHOO_ID" ] || YAHOO_ID="$(json_field "$YAHOO_JSON" installed.client_id)"
  YAHOO_SECRET="$(json_field "$YAHOO_JSON" client_secret)"
  [ -n "$YAHOO_SECRET" ] || YAHOO_SECRET="$(json_field "$YAHOO_JSON" installed.client_secret)"
  YAHOO_REDIRECT="$(json_field "$YAHOO_JSON" redirect_uri)"
  [ -n "$YAHOO_REDIRECT" ] || YAHOO_REDIRECT="$(json_field "$YAHOO_JSON" installed.redirect_uri)"
  if [ -n "$YAHOO_ID" ]; then
    /usr/libexec/PlistBuddy -c "Add :MMJYahooClientID string $YAHOO_ID" "$APP/Contents/Info.plist"
    if [ -n "$YAHOO_SECRET" ]; then
      /usr/libexec/PlistBuddy -c "Add :MMJYahooClientSecret string $YAHOO_SECRET" "$APP/Contents/Info.plist"
    fi
    if [ -n "$YAHOO_REDIRECT" ]; then
      /usr/libexec/PlistBuddy -c "Add :MMJYahooRedirectURI string $YAHOO_REDIRECT" "$APP/Contents/Info.plist"
    fi
  else
    echo "warning: $YAHOO_JSON has no client_id" >&2
  fi
fi
# The Microsoft OAuth client for Outlook / Microsoft 365 (Public Client with PKCE, redirect URI mailmatej://oauth/outlook):
# outlook-oauth-client.json (not in git) or MMJ_OUTLOOK_OAUTH_JSON: {"client_id": "...", "tenant": "common", "redirect_uri": "..."}.
OUTLOOK_JSON="${MMJ_OUTLOOK_OAUTH_JSON:-outlook-oauth-client.json}"
if [ -f "$OUTLOOK_JSON" ]; then
  OUTLOOK_ID="$(json_field "$OUTLOOK_JSON" client_id)"
  [ -n "$OUTLOOK_ID" ] || OUTLOOK_ID="$(json_field "$OUTLOOK_JSON" installed.client_id)"
  OUTLOOK_TENANT="$(json_field "$OUTLOOK_JSON" tenant)"
  [ -n "$OUTLOOK_TENANT" ] || OUTLOOK_TENANT="$(json_field "$OUTLOOK_JSON" installed.tenant)"
  OUTLOOK_REDIRECT="$(json_field "$OUTLOOK_JSON" redirect_uri)"
  [ -n "$OUTLOOK_REDIRECT" ] || OUTLOOK_REDIRECT="$(json_field "$OUTLOOK_JSON" installed.redirect_uri)"
  if [ -n "$OUTLOOK_ID" ]; then
    /usr/libexec/PlistBuddy -c "Add :MMJOutlookClientID string $OUTLOOK_ID" "$APP/Contents/Info.plist"
    if [ -n "$OUTLOOK_TENANT" ]; then
      /usr/libexec/PlistBuddy -c "Add :MMJOutlookTenant string $OUTLOOK_TENANT" "$APP/Contents/Info.plist"
    fi
    if [ -n "$OUTLOOK_REDIRECT" ]; then
      /usr/libexec/PlistBuddy -c "Add :MMJOutlookRedirectURI string $OUTLOOK_REDIRECT" "$APP/Contents/Info.plist"
    fi
  else
    echo "warning: $OUTLOOK_JSON has no client_id" >&2
  fi
fi
cp "Resources/$ICON.icns" "$APP/Contents/Resources/AppIcon.icns"
cp -R Resources/Licenses "$APP/Contents/Resources/"  # the open-source libraries' notices (linked from About)
for bundle in "$BIN"/*.bundle; do
  [ -e "$bundle" ] && cp -R "$bundle" "$APP/Contents/Resources/"
done

# Signing identity, best first:
#   1. MMJ_SIGN_IDENTITY if set (name or SHA-1 hash).
#   2. An "Apple Development" certificate (free Apple ID in Xcode): has a Team ID, so keychain access
#      survives rebuilds with no prompt.
#   3. The self-signed "MailMateJ Signing" certificate: stable, but the keychain asks once per build.
#   4. Ad hoc.
if [ -n "${MMJ_SIGN_IDENTITY:-}" ]; then
  IDENTITY="$MMJ_SIGN_IDENTITY"
else
  IDENTITY="$(security find-identity -v -p codesigning | awk '/"Apple Development:/ { print $2; exit }')"
  if [ -z "$IDENTITY" ] && security find-identity -p codesigning | grep -q '"MailMateJ Signing"'; then
    IDENTITY="MailMateJ Signing"
  fi
  IDENTITY="${IDENTITY:--}"
fi
codesign --force --deep --sign "$IDENTITY" "$APP"
touch "$APP"  # Make Finder/Dock pick up icon changes.
TEAM="$(codesign -dv "$APP" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
AUTHORITY="$(codesign -dv --verbose=2 "$APP" 2>&1 | sed -n 's/^Authority=//p' | head -1)"
if [ "$IDENTITY" = "-" ]; then
  echo "Built $APP ($CONFIG, ad-hoc signed: keychain will ask again after each rebuild; see README)"
elif [ "$TEAM" != "not set" ] && [ -n "$TEAM" ]; then
  echo "Built $APP ($CONFIG, signed by \"$AUTHORITY\", Team ID $TEAM)"
else
  echo "Built $APP ($CONFIG, signed with \"${AUTHORITY:-$IDENTITY}\", no Team ID: keychain asks once per build)"
fi
