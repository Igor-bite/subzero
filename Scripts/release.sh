#!/usr/bin/env bash
# Builds a release of Subzero for distribution via a Homebrew tap.
#
# Usage:
#   Scripts/release.sh <version> [--publish]
#
# Environment:
#   APP_IDENTITY    Developer ID signing identity, e.g.
#                   "Developer ID Application: Name (TEAMID)".
#                   Empty -> ad-hoc signature (local testing only).
#   NOTARY_PROFILE  notarytool keychain profile, created once with:
#                   xcrun notarytool store-credentials <profile> \
#                     --apple-id <id> --team-id <TEAMID> --password <app-specific-password>
#                   Empty -> notarization is skipped.
#   APP_PROFILE     Developer ID provisioning profile of the app (BUNDLE_ID) with the
#                   System Extension and Network Extension capabilities.
#   FILTER_PROFILE  Developer ID provisioning profile of the network filter (FILTER_BUNDLE_ID).
#                   Both set (and APP_IDENTITY) -> the network filter system extension is
#                   embedded and notarized with the app; otherwise the release has none.
#   BUNDLE_ID       App bundle id (default: com.klyuzhevigor.subzero).
#   FILTER_BUNDLE_ID  Filter bundle id (default: ${BUNDLE_ID}.filter).
#   TEAM_ID         Team of the profiles (default: the "(TEAMID)" in APP_IDENTITY).
#   GITHUB_REPO     owner/name of the app repository (default: from git remote "origin").
#   ARCHES          Architectures to build (default: "arm64 x86_64").
#   BUILD_NUMBER    CFBundleVersion (default: number of git commits).
#
# Requires a section for <version> in CHANGELOG.md (`## <version> — date`, `### Новое` / `### Исправлено`
# / `### Изменено`, items `- …`). It becomes the release notes; the app shows CHANGELOG.md of the tag
# on its «Обновления» page, so commit and push it before the release is created.
#
# Output (in dist/):
#   Subzero-<version>-notes.md  release notes, from CHANGELOG.md
#   Subzero-<version>.zip   archive to attach to the GitHub release (cask and in-app updates use it)
#   Subzero-<version>.dmg   disk image for manual downloads (app + link to /Applications)
#   subzero.rb              ready-to-commit cask for the tap repository
#
# --publish creates GitHub release v<version> with the zip and the dmg via `gh`.
# Requires a Developer ID signature and notarization.
set -euo pipefail

usage() {
  sed -n '2,/^set -euo/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//'
  exit "${1:-1}"
}

VERSION=""
PUBLISH=0
for arg in "$@"; do
  case "$arg" in
    --publish) PUBLISH=1 ;;
    -h|--help) usage 0 ;;
    -*) echo "Unknown option: $arg" >&2; usage ;;
    *) VERSION="$arg" ;;
  esac
done

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "ERROR: version must look like 1.2.3 (got '${VERSION}')" >&2
  usage
fi

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

APP_NAME=${APP_NAME:-Subzero}
BUNDLE_ID=${BUNDLE_ID:-com.klyuzhevigor.subzero}
FILTER_BUNDLE_ID=${FILTER_BUNDLE_ID:-${BUNDLE_ID}.filter}
APP_PROFILE=${APP_PROFILE:-}
FILTER_PROFILE=${FILTER_PROFILE:-}
TEAM_ID=${TEAM_ID:-}
CASK_TOKEN=$(tr '[:upper:]' '[:lower:]' <<<"$APP_NAME")
APP_IDENTITY=${APP_IDENTITY:-}
NOTARY_PROFILE=${NOTARY_PROFILE:-}
ARCHES=${ARCHES:-"arm64 x86_64"}
DIST="$ROOT/dist"
APP="$ROOT/${APP_NAME}.app"
ZIP_NAME="${APP_NAME}-${VERSION}.zip"
ZIP="$DIST/$ZIP_NAME"
TAG="v${VERSION}"

log() { printf '\n==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# --- Preconditions -----------------------------------------------------------

# Release notes: this version's section of CHANGELOG.md, its `### Раздел` headings as bold lines
# (older Subzero versions render release notes as inline Markdown only).
CHANGELOG="$ROOT/CHANGELOG.md"
NOTES="$DIST/${APP_NAME}-${VERSION}-notes.md"
[[ -f "$CHANGELOG" ]] || die "CHANGELOG.md not found"
NOTES_TEXT=$(awk -v v="$VERSION" '
  /^## / { tok = $2; gsub(/^\[|\]$/, "", tok); sub(/^v/, "", tok); inside = (tok == v); next }
  /^# / { inside = 0; next }
  !inside { next }
  /^### / { t = $0; sub(/^### +/, "", t); lines[++n] = "**" t "**"; next }
  { lines[++n] = $0 }
  END {
    first = 1; while (first <= n && lines[first] ~ /^[[:space:]]*$/) first++
    last = n; while (last >= first && lines[last] ~ /^[[:space:]]*$/) last--
    for (i = first; i <= last; i++) print lines[i]
  }
' "$CHANGELOG")
grep -q '^[-*] ' <<<"$NOTES_TEXT" \
  || die "CHANGELOG.md has no items for ${VERSION}: add a '## ${VERSION} — <date>' section with '### Новое' / '### Исправлено' and '- …' items"
if git rev-parse --git-dir >/dev/null 2>&1 && [[ -n "$(git status --porcelain -- "$CHANGELOG")" ]]; then
  warn "CHANGELOG.md has uncommitted changes: the app reads it from the release tag"
fi

if [[ -z "${GITHUB_REPO:-}" ]]; then
  REMOTE=$(git remote get-url origin 2>/dev/null || true)
  GITHUB_REPO=$(sed -E -n 's#^(git@github\.com:|https://github\.com/)([^/]+/[^/.]+)(\.git)?$#\2#p' <<<"$REMOTE")
fi
GITHUB_REPO=${GITHUB_REPO:-OWNER/subzero}

if git rev-parse --git-dir >/dev/null 2>&1; then
  BUILD_NUMBER=${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}
  if [[ -n "$(git status --porcelain)" ]]; then
    warn "working tree has uncommitted changes"
  fi
else
  BUILD_NUMBER=${BUILD_NUMBER:-1}
fi

SIGNED=0
if [[ -n "$APP_IDENTITY" ]]; then
  security find-identity -v -p codesigning | grep -qF "$APP_IDENTITY" \
    || die "signing identity not found in keychain: $APP_IDENTITY"
  [[ "$APP_IDENTITY" == "Developer ID Application:"* ]] \
    || warn "identity is not 'Developer ID Application' — Gatekeeper will reject it outside this Mac"
  SIGNED=1
else
  warn "APP_IDENTITY is empty: ad-hoc signature, the build is for local testing only"
fi

NETWORK_EXTENSION=0
if [[ -n "$APP_PROFILE" || -n "$FILTER_PROFILE" ]]; then
  [[ -n "$APP_PROFILE" && -n "$FILTER_PROFILE" ]] || die "set both APP_PROFILE and FILTER_PROFILE (or neither)"
  [[ $SIGNED -eq 1 ]] || die "APP_PROFILE/FILTER_PROFILE require APP_IDENTITY"
fi
if [[ -n "$APP_PROFILE" && -n "$FILTER_PROFILE" && $SIGNED -eq 1 ]]; then
  NETWORK_EXTENSION=1
elif [[ $SIGNED -eq 1 ]]; then
  warn "APP_PROFILE/FILTER_PROFILE not set: the release has no network extension (no domains, dropping or holding)"
fi

if [[ -n "$NOTARY_PROFILE" && $SIGNED -eq 0 ]]; then
  die "NOTARY_PROFILE requires APP_IDENTITY"
fi

if [[ $PUBLISH -eq 1 ]]; then
  [[ $SIGNED -eq 1 && -n "$NOTARY_PROFILE" ]] \
    || die "--publish requires APP_IDENTITY and NOTARY_PROFILE"
  [[ "$GITHUB_REPO" != OWNER/* ]] || die "set GITHUB_REPO or add git remote 'origin'"
  command -v gh >/dev/null || die "gh CLI not found"
  [[ -z "$(git status --porcelain)" ]] || die "--publish requires a clean working tree"
fi

# --- Tests & build -----------------------------------------------------------

log "Running tests"
swift test
command -v node >/dev/null || die "node is required for the Safari extension tests"
node --test "$ROOT"/Safari/Tests/*.test.cjs

log "Building ${APP_NAME} ${VERSION} (${BUILD_NUMBER}) for: ${ARCHES}"
ARCHES="$ARCHES" \
MARKETING_VERSION="$VERSION" \
BUILD_NUMBER="$BUILD_NUMBER" \
APP_IDENTITY="$APP_IDENTITY" \
APP_NAME="$APP_NAME" \
BUNDLE_ID="$BUNDLE_ID" \
FILTER_BUNDLE_ID="$FILTER_BUNDLE_ID" \
APP_PROFILE="$APP_PROFILE" \
FILTER_PROFILE="$FILTER_PROFILE" \
TEAM_ID="$TEAM_ID" \
  "$ROOT/Scripts/package_app.sh" release

log "Verifying signature"
codesign --verify --deep --strict --verbose=2 "$APP"
lipo -archs "$APP/Contents/MacOS/$APP_NAME"
# The extension sits inside the app, so the zip notarized below carries it too.
FILTER_SYSEXT="$APP/Contents/Library/SystemExtensions/${FILTER_BUNDLE_ID}.systemextension"
if [[ $NETWORK_EXTENSION -eq 1 ]]; then
  [[ -d "$FILTER_SYSEXT" ]] || die "the network extension is missing from ${APP_NAME}.app"
  codesign --verify --strict --verbose=2 "$FILTER_SYSEXT"
  lipo -archs "$FILTER_SYSEXT/Contents/MacOS/${FILTER_BUNDLE_ID}"
fi

rm -rf "$DIST"
mkdir -p "$DIST"
printf '%s\n' "$NOTES_TEXT" > "$NOTES"

make_zip() {
  rm -f "$ZIP"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
}

make_zip

# --- Notarization ------------------------------------------------------------

NOTARIZED=0
if [[ -n "$NOTARY_PROFILE" ]]; then
  log "Notarizing (this usually takes a few minutes)"
  xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait

  log "Stapling ticket"
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"

  # Rebuild the archive so it carries the stapled app.
  make_zip

  log "Gatekeeper assessment"
  spctl --assess --type execute --verbose=2 "$APP"
  NOTARIZED=1
else
  warn "NOTARY_PROFILE is empty: notarization skipped, Gatekeeper will block the app after download"
fi

# --- Disk image ----------------------------------------------------------------

DMG="$DIST/${APP_NAME}-${VERSION}.dmg"

make_dmg() {
  local root="$DIST/dmg-root"
  rm -rf "$root" "$DMG"
  mkdir -p "$root"
  ditto "$APP" "$root/${APP_NAME}.app"
  ln -s /Applications "$root/Applications"
  hdiutil create -volname "$APP_NAME" -srcfolder "$root" -ov -format UDZO "$DMG" >/dev/null
  rm -rf "$root"
}

log "Building disk image"
make_dmg
if [[ $SIGNED -eq 1 ]]; then
  codesign --force --sign "$APP_IDENTITY" --timestamp "$DMG"
fi
if [[ $NOTARIZED -eq 1 ]]; then
  log "Notarizing the disk image"
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
fi

SHA256=$(shasum -a 256 "$ZIP" | awk '{print $1}')

# --- Cask ----------------------------------------------------------------------

log "Rendering cask"
CASK="$DIST/${CASK_TOKEN}.rb"
sed \
  -e "s|@TOKEN@|${CASK_TOKEN}|g" \
  -e "s|@VERSION@|${VERSION}|g" \
  -e "s|@SHA256@|${SHA256}|g" \
  -e "s|@REPO@|${GITHUB_REPO}|g" \
  -e "s|@APP_NAME@|${APP_NAME}|g" \
  -e "s|@BUNDLE_ID@|${BUNDLE_ID}|g" \
  "$ROOT/Packaging/cask.rb.template" > "$CASK"

# --- Publish -------------------------------------------------------------------

if [[ $PUBLISH -eq 1 ]]; then
  log "Creating GitHub release ${TAG} in ${GITHUB_REPO}"
  gh release create "$TAG" "$ZIP" "$DMG" \
    --repo "$GITHUB_REPO" \
    --title "${APP_NAME} ${VERSION}" \
    --notes-file "$NOTES"
fi

# --- Summary -------------------------------------------------------------------

cat <<EOF

Done.
  Version:    ${VERSION} (${BUILD_NUMBER})
  Archive:    ${ZIP}
  DMG:        ${DMG}
  SHA-256:    ${SHA256}
  Cask:       ${CASK}
  Notes:      ${NOTES}
  Signed:     $([[ $SIGNED -eq 1 ]] && echo "Developer ID" || echo "ad-hoc (NOT for distribution)")
  Notarized:  $([[ $NOTARIZED -eq 1 ]] && echo yes || echo no)
  Filter:     $([[ $NETWORK_EXTENSION -eq 1 ]] && echo "embedded (${FILTER_BUNDLE_ID})" || echo "not embedded")
EOF

if [[ $PUBLISH -eq 0 && $NOTARIZED -eq 1 ]]; then
  cat <<EOF

Next:
  gh release create ${TAG} "${ZIP}" "${DMG}" --repo ${GITHUB_REPO} --title "${APP_NAME} ${VERSION}" --notes-file "${NOTES}" --target main
  cp "${CASK}" <tap-repo>/Casks/ && commit && push
EOF
fi
