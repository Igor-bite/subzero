#!/usr/bin/env bash
set -euo pipefail

CONF=${1:-release}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

APP_NAME=${APP_NAME:-Subzero}
BUNDLE_ID=${BUNDLE_ID:-com.klyuzhevigor.subzero}
MACOS_MIN_VERSION=${MACOS_MIN_VERSION:-15.0}
# 0: regular app with a Dock icon (can still be hidden from the Dock in settings).
MENU_BAR_APP=${MENU_BAR_APP:-0}
SIGNING_MODE=${SIGNING_MODE:-}
APP_IDENTITY=${APP_IDENTITY:-}
MARKETING_VERSION=${MARKETING_VERSION:-0.1.0}
BUILD_NUMBER=${BUILD_NUMBER:-1}
# 1: embed the Safari extension (Contents/PlugIns/SubzeroSafari.appex).
SAFARI_EXTENSION=${SAFARI_EXTENSION:-1}
SAFARI_EXT_NAME=SubzeroSafari
SAFARI_BUNDLE_ID="${BUNDLE_ID}.safari"
# SwiftPM products. The app's executable is copied as Contents/MacOS/${APP_NAME}.
APP_PRODUCT=Subzero
FILTER_PRODUCT=SubzeroFilter
# Network Extension (content filter), a system extension in
# Contents/Library/SystemExtensions. Embedded only in a signed build with both
# provisioning profiles (Developer ID): BUNDLE_ID with System Extension, Network
# Extensions and App Groups (TEAM_ID.*); FILTER_BUNDLE_ID with Network Extensions and App Groups.
APP_PROFILE=${APP_PROFILE:-}
FILTER_PROFILE=${FILTER_PROFILE:-}
FILTER_BUNDLE_ID=${FILTER_BUNDLE_ID:-${BUNDLE_ID}.filter}
# Default: the "(TEAMID)" at the end of APP_IDENTITY.
TEAM_ID=${TEAM_ID:-}
# 1: the demo (Scripts/run_demo.sh), the app over a made-up Mac: see Sources/Subzero/Demo.
DEMO=${DEMO:-0}

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# The demo must never pass for the real app or carry its extensions.
DEMO_INFO_KEYS=""
if [[ "$DEMO" == "1" ]]; then
  [[ "$CONF" == "debug" ]] || die "DEMO=1 needs a debug build: the demo's code is not in a release one"
  [[ "$APP_NAME" != "Subzero" && "$BUNDLE_ID" != "com.klyuzhevigor.subzero" ]] || die "DEMO=1 needs its own APP_NAME and BUNDLE_ID"
  [[ -z "$APP_PROFILE" && -z "$FILTER_PROFILE" ]] || die "DEMO=1 has no network extension: unset APP_PROFILE and FILTER_PROFILE"
  [[ "$SAFARI_EXTENSION" == "0" ]] || die "DEMO=1 has no Safari extension: set SAFARI_EXTENSION=0"
  DEMO_INFO_KEYS="<key>SubzeroDemo</key><true/>"
fi

# --- Network Extension: embed or skip ------------------------------------------
NETWORK_EXTENSION=0
NETWORK_EXTENSION_SKIPPED=""
if [[ -n "$APP_PROFILE" || -n "$FILTER_PROFILE" ]]; then
  [[ -n "$APP_PROFILE" && -n "$FILTER_PROFILE" ]] || die "set both APP_PROFILE and FILTER_PROFILE (or neither)"
  [[ -f "$APP_PROFILE" ]] || die "APP_PROFILE not found: $APP_PROFILE"
  [[ -f "$FILTER_PROFILE" ]] || die "FILTER_PROFILE not found: $FILTER_PROFILE"
  if [[ "$SIGNING_MODE" == "adhoc" || -z "$APP_IDENTITY" ]]; then
    NETWORK_EXTENSION_SKIPPED="the build is signed ad-hoc (set APP_IDENTITY)"
  else
    NETWORK_EXTENSION=1
  fi
else
  NETWORK_EXTENSION_SKIPPED="no APP_PROFILE/FILTER_PROFILE"
fi

if [[ "$NETWORK_EXTENSION" == "1" ]]; then
  if [[ -z "$TEAM_ID" && "$APP_IDENTITY" =~ \(([A-Z0-9]{10})\)$ ]]; then
    TEAM_ID="${BASH_REMATCH[1]}"
  fi
  [[ "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || die "cannot tell the team from APP_IDENTITY: set TEAM_ID"
  # Identifiers end up in a code requirement and a path (FilterConfiguration checks the same).
  for id in "$BUNDLE_ID" "$FILTER_BUNDLE_ID"; do
    [[ "$id" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || die "not a bundle identifier: $id"
  done
  [[ "$FILTER_BUNDLE_ID" != "$BUNDLE_ID" ]] || die "FILTER_BUNDLE_ID must differ from BUNDLE_ID"
  # The Mach service name must start with an app group of the extension.
  # It carries the build number: on an upgrade the old extension's launchd job still owns its
  # endpoint while the new one starts, and launchd drops a duplicate name from the new job for
  # good ("endpoint … already registered by owner"), leaving the app unable to connect until a
  # reboot. A per-build name never collides; the app reads the same value from its Info.plist.
  [[ "$BUILD_NUMBER" =~ ^[A-Za-z0-9]+$ ]] || die "BUILD_NUMBER must be letters and digits only: $BUILD_NUMBER"
  APP_GROUP="${TEAM_ID}.${BUNDLE_ID}"
  FILTER_MACH_SERVICE="${APP_GROUP}.filter.xpc.${BUILD_NUMBER}"
  FILTER_EXTENSION="${FILTER_BUNDLE_ID}.systemextension"
fi

ARCH_LIST=( ${ARCHES:-} )
if [[ ${#ARCH_LIST[@]} -eq 0 ]]; then
  HOST_ARCH=$(uname -m)
  ARCH_LIST=("$HOST_ARCH")
fi

# Build all architectures in one invocation: SwiftPM emits a universal binary.
# Separate per-arch builds share one output dir on newer toolchains and overwrite each other.
ARCH_FLAGS=()
for ARCH in "${ARCH_LIST[@]}"; do
  ARCH_FLAGS+=(--arch "$ARCH")
done
swift build -c "$CONF" "${ARCH_FLAGS[@]}"

APP="$ROOT/${APP_NAME}.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"

# Convert Icon.icon to Icon.icns if present (requires iconutil).
ICON_SOURCE="$ROOT/Icon.icon"
ICON_TARGET="$ROOT/Icon.icns"
if [[ -f "$ICON_SOURCE" ]]; then
  iconutil --convert icns --output "$ICON_TARGET" "$ICON_SOURCE"
fi

LSUI_VALUE="false"
if [[ "$MENU_BAR_APP" == "1" ]]; then
  LSUI_VALUE="true"
fi

# Where the app finds its filter (FilterConfiguration.fromMainBundle).
FILTER_INFO_KEYS=""
if [[ "$NETWORK_EXTENSION" == "1" ]]; then
  FILTER_INFO_KEYS="<key>SubzeroFilterBundleID</key><string>${FILTER_BUNDLE_ID}</string>
    <key>SubzeroFilterMachService</key><string>${FILTER_MACH_SERVICE}</string>"
fi

BUILD_TIMESTAMP=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
GIT_COMMIT=$(git rev-parse --short HEAD 2>/dev/null || echo "unknown")

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
    <key>CFBundleExecutable</key><string>${APP_NAME}</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${MARKETING_VERSION}</string>
    <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key><string>${MACOS_MIN_VERSION}</string>
    <key>LSUIElement</key><${LSUI_VALUE}/>
    <key>CFBundleIconFile</key><string>Icon</string>
    <key>CFBundleDevelopmentRegion</key><string>ru</string>
    <key>CFBundleLocalizations</key><array><string>ru</string></array>
    <key>NSLocalNetworkUsageDescription</key><string>Нужно для мониторинга трафика: ${APP_NAME} проверяет, каким путём соединения уходят в интернет — через VPN или мимо. Для этого отправляются пробы, как в traceroute, и первым на них отвечает ваш роутер — это и есть обращение к локальной сети. Другие устройства в сети ${APP_NAME} не ищет и к ним не подключается.</string>
    <key>BuildTimestamp</key><string>${BUILD_TIMESTAMP}</string>
    <key>GitCommit</key><string>${GIT_COMMIT}</string>
    ${FILTER_INFO_KEYS}
    ${DEMO_INFO_KEYS}
</dict>
</plist>
PLIST

build_product_path() {
  local name="$1"
  # Ask SwiftPM: the output layout differs between toolchain versions.
  echo "$(swift build -c "$CONF" "${ARCH_FLAGS[@]}" --show-bin-path)/$name"
}

verify_binary_arches() {
  local binary="$1"; shift
  local expected=("$@")
  local actual
  actual=$(lipo -archs "$binary")
  local actual_count expected_count
  actual_count=$(wc -w <<<"$actual" | tr -d ' ')
  expected_count=${#expected[@]}
  if [[ "$actual_count" -ne "$expected_count" ]]; then
    echo "ERROR: $binary arch mismatch (expected: ${expected[*]}, actual: ${actual})" >&2
    exit 1
  fi
  for arch in "${expected[@]}"; do
    if [[ "$actual" != *"$arch"* ]]; then
      echo "ERROR: $binary missing arch $arch (have: ${actual})" >&2
      exit 1
    fi
  done
}

install_binary() {
  local name="$1"
  local dest="$2"
  local src
  src=$(build_product_path "$name")
  if [[ ! -f "$src" ]]; then
    echo "ERROR: Missing ${name} build at ${src}" >&2
    exit 1
  fi
  cp "$src" "$dest"
  chmod +x "$dest"
  verify_binary_arches "$dest" "${ARCH_LIST[@]}"
}

install_binary "$APP_PRODUCT" "$APP/Contents/MacOS/$APP_NAME"

# Bundle app resources (if any).
APP_RESOURCES_DIR="$ROOT/Sources/$APP_PRODUCT/Resources"
if [[ -d "$APP_RESOURCES_DIR" ]]; then
  cp -R "$APP_RESOURCES_DIR/." "$APP/Contents/Resources/"
fi

# SwiftPM resource bundles are emitted next to the built binary. Test targets'
# bundles (fixtures of `swift test`) land there too: they are not the app's.
PREFERRED_BUILD_DIR="$(dirname "$(build_product_path "$APP_PRODUCT")")"
shopt -s nullglob
SWIFTPM_BUNDLES=("${PREFERRED_BUILD_DIR}/"*.bundle)
shopt -u nullglob
if [[ ${#SWIFTPM_BUNDLES[@]} -gt 0 ]]; then
  for bundle in "${SWIFTPM_BUNDLES[@]}"; do
    [[ "$(basename "$bundle")" == *Tests.bundle ]] && continue
    cp -R "$bundle" "$APP/Contents/Resources/"
  done
fi

# Embed frameworks if any exist in the build folder.
FRAMEWORK_DIRS=(".build/$CONF" ".build/${ARCH_LIST[0]}-apple-macosx/$CONF")
for dir in "${FRAMEWORK_DIRS[@]}"; do
  if compgen -G "${dir}/*.framework" >/dev/null; then
    cp -R "${dir}/"*.framework "$APP/Contents/Frameworks/"
    chmod -R a+rX "$APP/Contents/Frameworks"
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/$APP_NAME"
    break
  fi
done

if [[ -f "$ICON_TARGET" ]]; then
  cp "$ICON_TARGET" "$APP/Contents/Resources/Icon.icns"
fi

# --- Safari extension ----------------------------------------------------------
# A Safari web extension is an app extension bundle: a tiny native handler
# (Safari/Handler, compiled here with swiftc because SwiftPM cannot build .appex)
# plus the web extension files (Safari/Extension) in its Resources.
build_safari_extension() {
  local src="$ROOT/Safari"
  local appex="$APP/Contents/PlugIns/${SAFARI_EXT_NAME}.appex"
  local work="$ROOT/.build/safari"
  rm -rf "$work"
  mkdir -p "$work" "$appex/Contents/MacOS" "$appex/Contents/Resources/images"

  local sdk
  sdk=$(xcrun --sdk macosx --show-sdk-path)
  local slices=()
  for ARCH in "${ARCH_LIST[@]}"; do
    xcrun swiftc -O -swift-version 5 -parse-as-library -application-extension \
      -sdk "$sdk" -target "${ARCH}-apple-macos${MACOS_MIN_VERSION}" \
      -module-name "$SAFARI_EXT_NAME" \
      -Xlinker -e -Xlinker _NSExtensionMain -Xlinker -application_extension \
      "$src/Handler/SafariWebExtensionHandler.swift" \
      -o "$work/${SAFARI_EXT_NAME}-${ARCH}"
    slices+=("$work/${SAFARI_EXT_NAME}-${ARCH}")
  done
  lipo -create "${slices[@]}" -output "$appex/Contents/MacOS/$SAFARI_EXT_NAME"
  verify_binary_arches "$appex/Contents/MacOS/$SAFARI_EXT_NAME" "${ARCH_LIST[@]}"

  cat > "$appex/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>${SAFARI_EXT_NAME}</string>
    <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key><string>${SAFARI_BUNDLE_ID}</string>
    <key>CFBundleExecutable</key><string>${SAFARI_EXT_NAME}</string>
    <key>CFBundlePackageType</key><string>XPC!</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleShortVersionString</key><string>${MARKETING_VERSION}</string>
    <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
    <key>CFBundleDevelopmentRegion</key><string>ru</string>
    <key>LSMinimumSystemVersion</key><string>${MACOS_MIN_VERSION}</string>
    <key>NSHumanReadableCopyright</key><string>MIT License</string>
    <key>NSExtension</key>
    <dict>
        <key>NSExtensionPointIdentifier</key><string>com.apple.Safari.web-extension</string>
        <key>NSExtensionPrincipalClass</key><string>SafariWebExtensionHandler</string>
    </dict>
</dict>
</plist>
PLIST

  cp -R "$src/Extension/." "$appex/Contents/Resources/"
  # The manifest carries the app version (Safari shows it and uses it for updates).
  sed -i '' -E "s/\"version\": \"[0-9.]+\"/\"version\": \"${MARKETING_VERSION}\"/" "$appex/Contents/Resources/manifest.json"
  grep -q "\"version\": \"${MARKETING_VERSION}\"" "$appex/Contents/Resources/manifest.json" \
    || { echo "ERROR: could not set the extension version" >&2; exit 1; }

  # Icons from the app icon.
  if [[ -f "$ICON_TARGET" ]]; then
    local master="$work/icon.png"
    sips -s format png "$ICON_TARGET" --out "$master" >/dev/null
    local size
    for size in 48 96 128 256 512; do
      sips -z "$size" "$size" "$master" --out "$appex/Contents/Resources/images/icon-${size}.png" >/dev/null
    done
    for size in 16 32; do
      sips -z "$size" "$size" "$master" --out "$appex/Contents/Resources/images/toolbar-${size}.png" >/dev/null
    done
  fi
}

if [[ "$SAFARI_EXTENSION" == "1" ]]; then
  build_safari_extension
fi

# --- Network Extension -----------------------------------------------------------
# A content-filter system extension: the SubzeroFilter executable, named after its
# bundle id, with its own Info.plist and provisioning profile. The system runs it as root
# and instantiates the provider class from NEProviderClasses.
FILTER_PROVIDER_CLASS="${FILTER_PRODUCT}.FilterProvider"

build_filter_extension() {
  local sysext="$APP/Contents/Library/SystemExtensions/${FILTER_EXTENSION}"
  mkdir -p "$sysext/Contents/MacOS"
  install_binary "$FILTER_PRODUCT" "$sysext/Contents/MacOS/${FILTER_BUNDLE_ID}"

  # The class NE looks up by name must exist under that name in the binary.
  local mangled="_TtC${#FILTER_PRODUCT}${FILTER_PRODUCT}14FilterProvider"
  # (grep without -q: an early exit would fail the pipe under pipefail.)
  nm "$sysext/Contents/MacOS/${FILTER_BUNDLE_ID}" | grep "_OBJC_CLASS_\$_${mangled}\$" >/dev/null \
    || die "${FILTER_PROVIDER_CLASS} not found in the ${FILTER_PRODUCT} binary"

  cat > "$sysext/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>${FILTER_PRODUCT}</string>
    <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key><string>${FILTER_BUNDLE_ID}</string>
    <key>CFBundleExecutable</key><string>${FILTER_BUNDLE_ID}</string>
    <key>CFBundlePackageType</key><string>SYSX</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleShortVersionString</key><string>${MARKETING_VERSION}</string>
    <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
    <key>CFBundleDevelopmentRegion</key><string>ru</string>
    <key>LSMinimumSystemVersion</key><string>${MACOS_MIN_VERSION}</string>
    <key>NSHumanReadableCopyright</key><string>MIT License</string>
    <key>NSSystemExtensionUsageDescription</key><string>Сетевой фильтр ${APP_NAME} узнаёт домены соединений защищаемых программ и сбрасывает соединения, которые идут мимо VPN.</string>
    <key>NetworkExtension</key>
    <dict>
        <key>NEMachServiceName</key><string>${FILTER_MACH_SERVICE}</string>
        <key>NEProviderClasses</key>
        <dict>
            <key>com.apple.networkextension.filter-data</key><string>${FILTER_PROVIDER_CLASS}</string>
        </dict>
    </dict>
</dict>
</plist>
PLIST

  cp "$FILTER_PROFILE" "$sysext/Contents/embedded.provisionprofile"
  cp "$APP_PROFILE" "$APP/Contents/embedded.provisionprofile"
}

if [[ "$NETWORK_EXTENSION" == "1" ]]; then
  build_filter_extension
fi

# Ensure contents are writable before stripping attributes and signing.
chmod -R u+w "$APP"

# Strip extended attributes to prevent AppleDouble files that break code sealing.
xattr -cr "$APP"
find "$APP" -name '._*' -delete

ENTITLEMENTS_DIR="$ROOT/.build/entitlements"
DEFAULT_ENTITLEMENTS="$ENTITLEMENTS_DIR/${APP_NAME}.entitlements"
mkdir -p "$ENTITLEMENTS_DIR"

APP_ENTITLEMENTS=${APP_ENTITLEMENTS:-$DEFAULT_ENTITLEMENTS}
if [[ ! -f "$APP_ENTITLEMENTS" ]]; then
  cat > "$APP_ENTITLEMENTS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <!-- Add entitlements here if needed. -->
</dict>
</plist>
PLIST
fi

# Entitlements of a build with the filter: the app installs the system extension, both
# share the app group (it prefixes the Mach service) and the content-filter capability.
# Every value must be one the bundle's provisioning profile grants (checked after signing).
add_filter_entitlements() {
  local file="$1"; shift
  local pb=/usr/libexec/PlistBuddy
  local key
  for key in com.apple.application-identifier com.apple.developer.team-identifier \
    com.apple.developer.networking.networkextension com.apple.security.application-groups \
    com.apple.developer.system-extension.install; do
    "$pb" -c "Delete :${key}" "$file" >/dev/null 2>&1 || true
  done
  "$pb" -c "Add :com.apple.application-identifier string ${TEAM_ID}.$1" "$file"
  "$pb" -c "Add :com.apple.developer.team-identifier string ${TEAM_ID}" "$file"
  "$pb" -c "Add :com.apple.developer.networking.networkextension array" "$file"
  "$pb" -c "Add :com.apple.developer.networking.networkextension:0 string content-filter-provider-systemextension" "$file"
  "$pb" -c "Add :com.apple.security.application-groups array" "$file"
  "$pb" -c "Add :com.apple.security.application-groups:0 string ${APP_GROUP}" "$file"
  if [[ "${2:-}" == "install" ]]; then
    "$pb" -c "Add :com.apple.developer.system-extension.install bool true" "$file"
  fi
  plutil -lint "$file" >/dev/null
}

if [[ "$NETWORK_EXTENSION" == "1" ]]; then
  # Generated on every build, next to (never over) the plain entitlements.
  APP_SIGN_ENTITLEMENTS="$ENTITLEMENTS_DIR/${APP_NAME}-filter-host.entitlements"
  FILTER_ENTITLEMENTS="$ENTITLEMENTS_DIR/${APP_NAME}-filter.entitlements"
  cp "$APP_ENTITLEMENTS" "$APP_SIGN_ENTITLEMENTS"
  add_filter_entitlements "$APP_SIGN_ENTITLEMENTS" "$BUNDLE_ID" install
  cat > "$FILTER_ENTITLEMENTS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict/>
</plist>
PLIST
  add_filter_entitlements "$FILTER_ENTITLEMENTS" "$FILTER_BUNDLE_ID"
else
  APP_SIGN_ENTITLEMENTS="$APP_ENTITLEMENTS"
fi

if [[ "$SIGNING_MODE" == "adhoc" || -z "$APP_IDENTITY" ]]; then
  CODESIGN_ARGS=(--force --sign "-")
else
  CODESIGN_ARGS=(--force --timestamp --options runtime --sign "$APP_IDENTITY")
fi

# Sign embedded frameworks and their nested binaries before the app bundle.
sign_frameworks() {
  local fw
  for fw in "$APP/Contents/Frameworks/"*.framework; do
    if [[ ! -d "$fw" ]]; then
      continue
    fi
    while IFS= read -r -d '' bin; do
      codesign "${CODESIGN_ARGS[@]}" "$bin"
    done < <(find "$fw" -type f -perm -111 -print0)
    codesign "${CODESIGN_ARGS[@]}" "$fw"
  done
}
sign_frameworks

# Nested code before the app. The extension must be sandboxed or Safari ignores it.
SAFARI_APPEX="$APP/Contents/PlugIns/${SAFARI_EXT_NAME}.appex"
if [[ -d "$SAFARI_APPEX" ]]; then
  codesign "${CODESIGN_ARGS[@]}" \
    --entitlements "$ROOT/Safari/${SAFARI_EXT_NAME}.entitlements" \
    "$SAFARI_APPEX"
fi

# The system extension, signed before the app. No --identifier: its code identifier is
# its bundle id, which the app's XPC peer requirement pins.
FILTER_SYSEXT="$APP/Contents/Library/SystemExtensions/${FILTER_EXTENSION:-none}"
if [[ "$NETWORK_EXTENSION" == "1" ]]; then
  codesign "${CODESIGN_ARGS[@]}" \
    --entitlements "$FILTER_ENTITLEMENTS" \
    "$FILTER_SYSEXT"
fi

codesign "${CODESIGN_ARGS[@]}" \
  --entitlements "$APP_SIGN_ENTITLEMENTS" \
  "$APP"

# --- Checks ----------------------------------------------------------------------
# Signature identifier, team and hardened runtime of a signed bundle.
check_signature() {
  local bundle="$1" identifier="$2"
  local details
  details=$(codesign -d --verbose=2 "$bundle" 2>&1)
  grep -qx "Identifier=${identifier}" <<<"$details" \
    || die "$(basename "$bundle"): code identifier is not ${identifier}"
  grep -qx "TeamIdentifier=${TEAM_ID}" <<<"$details" \
    || die "$(basename "$bundle"): not signed by team ${TEAM_ID}"
  grep -Eq "^CodeDirectory .*flags=.*\(runtime\)" <<<"$details" \
    || die "$(basename "$bundle"): no hardened runtime"
  grep -q "^Timestamp=" <<<"$details" \
    || die "$(basename "$bundle"): no secure timestamp"
}

if [[ "$NETWORK_EXTENSION" == "1" ]]; then
  echo "==> Checking the signatures and provisioning profiles"
  codesign --verify --deep --strict --verbose=2 "$APP"
  codesign --verify --strict --verbose=2 "$FILTER_SYSEXT"
  check_signature "$FILTER_SYSEXT" "$FILTER_BUNDLE_ID"
  check_signature "$APP" "$BUNDLE_ID"
  echo "--- ${APP_NAME}.app entitlements"
  codesign -d --entitlements - --xml "$APP" 2>/dev/null | plutil -p -
  echo "--- ${FILTER_EXTENSION} entitlements"
  codesign -d --entitlements - --xml "$FILTER_SYSEXT" 2>/dev/null | plutil -p -
  swift "$ROOT/Scripts/check_provisioning.swift" "$FILTER_SYSEXT" "$TEAM_ID"
  swift "$ROOT/Scripts/check_provisioning.swift" "$APP" "$TEAM_ID"
  echo "Embedded Network Extension ${FILTER_BUNDLE_ID} (Mach service ${FILTER_MACH_SERVICE})"
else
  echo "Network Extension skipped: ${NETWORK_EXTENSION_SKIPPED}. The route monitor works without domains, dropping and holding."
fi

echo "Created $APP"
